package com.fynalliance.practicemanager;

import android.content.Intent;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.Signature;
import android.net.Uri;
import android.os.Build;
import android.os.StatFs;
import android.provider.Settings;

import androidx.core.content.FileProvider;
import androidx.core.content.pm.PackageInfoCompat;

import com.getcapacitor.JSObject;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Mandatory in-app updates for the Android app (see mobileUpdates.js).
 *
 * The web layer decides WHEN to update; this plugin does what the WebView
 * cannot: read the installed version from Android itself (not from anything
 * the user could edit), fetch the update manifest without CORS, download the
 * APK into the app's private cache, verify it, and open the system installer.
 *
 * An APK is handed to the installer only if ALL of these hold:
 *   - its SHA-256 equals the published checksum,
 *   - its package name is this app's,
 *   - its versionCode is the published one and higher than the installed one,
 *   - it is signed by exactly the same certificate(s) as the installed app.
 * Installation always goes through Android's own installer screen - never silent.
 * Updating in place keeps all app data (same package, same signing key).
 */
@CapacitorPlugin(name = "AppUpdater")
public class AppUpdaterPlugin extends Plugin {

    private static final int MAX_ATTEMPTS = 4;
    private static final long MAX_MANIFEST_BYTES = 64 * 1024;
    private static final long STORAGE_MARGIN = 20L * 1024 * 1024;

    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private final AtomicBoolean downloading = new AtomicBoolean(false);
    private volatile boolean cancelRequested = false;

    /** Rejection with a stable code the web layer maps to a message. */
    private static class UpdateException extends Exception {
        final String code;
        UpdateException(String code, String message) { super(message); this.code = code; }
    }

    // ------------------------------------------------------------------ version

    @PluginMethod
    public void getInstalledVersion(PluginCall call) {
        try {
            PackageInfo info = installedInfo(0);
            JSObject r = new JSObject();
            r.put("versionCode", PackageInfoCompat.getLongVersionCode(info));
            r.put("versionName", info.versionName == null ? "" : info.versionName);
            r.put("packageName", getContext().getPackageName());
            call.resolve(r);
        } catch (Exception e) {
            call.reject("Could not read the installed version", "VERSION_UNKNOWN", e);
        }
    }

    // ----------------------------------------------------------------- manifest

    /** GET a small JSON file (the update manifest). Native, so no CORS and no WebView cache. */
    @PluginMethod
    public void fetchText(PluginCall call) {
        String url = call.getString("url");
        if (url == null || !url.startsWith("https://")) { call.reject("An https URL is required", "BAD_URL"); return; }
        executor.execute(() -> {
            HttpURLConnection c = null;
            try {
                c = open(url, 0);
                int code = c.getResponseCode();
                if (code == 404) { call.reject("Not found", "NOT_FOUND"); return; }
                if (code != 200) { call.reject("HTTP " + code, "HTTP_" + code); return; }
                try (InputStream in = c.getInputStream(); ByteArrayOutputStream out = new ByteArrayOutputStream()) {
                    byte[] buf = new byte[8192];
                    int n;
                    while ((n = in.read(buf)) != -1) {
                        out.write(buf, 0, n);
                        if (out.size() > MAX_MANIFEST_BYTES) { call.reject("Manifest too large", "BAD_MANIFEST"); return; }
                    }
                    JSObject r = new JSObject();
                    r.put("text", out.toString(StandardCharsets.UTF_8.name()));
                    call.resolve(r);
                }
            } catch (IOException e) {
                call.reject("Network error: " + e.getMessage(), "NETWORK_ERROR");
            } finally {
                if (c != null) c.disconnect();
            }
        });
    }

    // ----------------------------------------------------------------- download

    @PluginMethod
    public void download(PluginCall call) {
        final String url = call.getString("url");
        final String sha256 = lower(call.getString("sha256"));
        final long size = longArg(call, "size");
        final long versionCode = longArg(call, "versionCode");
        if (url == null || !url.startsWith("https://")) { call.reject("An https URL is required", "BAD_URL"); return; }
        if (sha256 == null || !sha256.matches("[0-9a-f]{64}")) { call.reject("A SHA-256 checksum is required", "BAD_MANIFEST"); return; }
        if (versionCode <= 0) { call.reject("A versionCode is required", "BAD_MANIFEST"); return; }
        if (!downloading.compareAndSet(false, true)) { call.reject("A download is already running", "DOWNLOAD_IN_PROGRESS"); return; }
        cancelRequested = false;
        executor.execute(() -> {
            try {
                File apk = downloadVerified(url, sha256, size, versionCode);
                JSObject r = new JSObject();
                r.put("path", apk.getAbsolutePath());
                call.resolve(r);
            } catch (UpdateException e) {
                call.reject(e.getMessage(), e.code);
            } catch (Exception e) {
                call.reject("Download failed: " + e.getMessage(), "DOWNLOAD_FAILED");
            } finally {
                downloading.set(false);
            }
        });
    }

    @PluginMethod
    public void cancelDownload(PluginCall call) {
        cancelRequested = true;
        call.resolve();
    }

    private File updatesDir() {
        File dir = new File(getContext().getCacheDir(), "updates");
        //noinspection ResultOfMethodCallIgnored
        dir.mkdirs();
        return dir;
    }

    private File downloadVerified(String url, String sha256, long size, long versionCode) throws Exception {
        long installed = PackageInfoCompat.getLongVersionCode(installedInfo(0));
        if (versionCode <= installed) throw new UpdateException("NOT_NEWER", "This version is already installed");

        File dir = updatesDir();
        File done = new File(dir, "pm-" + versionCode + ".apk");
        File part = new File(dir, "pm-" + versionCode + ".part");
        File meta = new File(dir, "pm-" + versionCode + ".sha");

        // Already downloaded and still intact (e.g. the installer was cancelled).
        if (done.exists()) {
            if (sha256.equals(fileSha256(done))) { verifyApk(done, versionCode); return done; }
            //noinspection ResultOfMethodCallIgnored
            done.delete();
        }
        // A partial file is resumed only if it belongs to the same published APK.
        if (!sha256.equals(readSmall(meta))) {
            //noinspection ResultOfMethodCallIgnored
            part.delete();
            writeSmall(meta, sha256);
        }

        long need = (size > 0 ? size : 100L * 1024 * 1024) - part.length() + STORAGE_MARGIN;
        long free = new StatFs(dir.getPath()).getAvailableBytes();
        if (free < need) {
            throw new UpdateException("INSUFFICIENT_STORAGE",
                    "Not enough free storage: " + mb(need) + " MB needed, " + mb(free) + " MB free");
        }

        for (int attempt = 1; ; attempt++) {
            try {
                fetchInto(url, part, size);
                break;
            } catch (UpdateException e) {
                throw e;
            } catch (IOException e) {
                if (cancelRequested) throw new UpdateException("CANCELLED", "Download cancelled");
                if (attempt >= MAX_ATTEMPTS) {
                    throw new UpdateException("NETWORK_ERROR", "The download was interrupted - check the internet connection");
                }
                sleepOrCancel(2000L << (attempt - 1));   // 2s, 4s, 8s - resumes where it stopped
            }
        }

        if (size > 0 && part.length() != size) {
            //noinspection ResultOfMethodCallIgnored
            part.delete();
            throw new UpdateException("CORRUPT_DOWNLOAD", "The downloaded file has the wrong size");
        }
        if (!sha256.equals(fileSha256(part))) {
            //noinspection ResultOfMethodCallIgnored
            part.delete();
            throw new UpdateException("CHECKSUM_MISMATCH", "The downloaded file failed the checksum check");
        }
        if (!part.renameTo(done)) throw new UpdateException("DOWNLOAD_FAILED", "Could not save the update");
        try {
            verifyApk(done, versionCode);
        } catch (UpdateException e) {
            //noinspection ResultOfMethodCallIgnored
            done.delete();
            throw e;
        }
        return done;
    }

    private void fetchInto(String url, File part, long size) throws IOException, UpdateException {
        long have = part.length();
        if (size > 0 && have >= size) {
            if (have == size) return;
            //noinspection ResultOfMethodCallIgnored
            part.delete();
            have = 0;
        }
        HttpURLConnection c = open(url, have);
        try {
            int code = c.getResponseCode();
            boolean append;
            long total;
            if (code == 206) {
                append = true;
                total = have + c.getContentLengthLong();
            } else if (code == 200) {
                append = false;   // server ignored the range: start over
                have = 0;
                total = c.getContentLengthLong();
            } else if (code == 416) {
                //noinspection ResultOfMethodCallIgnored
                part.delete();
                throw new IOException("Range not satisfiable - restarting");
            } else if (code == 404) {
                throw new UpdateException("NOT_FOUND", "The update file is not on the server");
            } else {
                throw new IOException("HTTP " + code);
            }
            if (total <= 0 && size > 0) total = size;
            try (InputStream in = c.getInputStream(); OutputStream out = new FileOutputStream(part, append)) {
                byte[] buf = new byte[64 * 1024];
                long done = have, lastEmit = 0;
                int lastPct = -1, n;
                emitProgress(done, total);
                while ((n = in.read(buf)) != -1) {
                    if (cancelRequested) throw new UpdateException("CANCELLED", "Download cancelled");
                    out.write(buf, 0, n);
                    done += n;
                    int pct = total > 0 ? (int) (done * 100 / total) : -1;
                    long now = System.currentTimeMillis();
                    if (pct != lastPct && now - lastEmit > 200) { emitProgress(done, total); lastPct = pct; lastEmit = now; }
                }
                emitProgress(done, total);
            }
        } finally {
            c.disconnect();
        }
    }

    private void emitProgress(long done, long total) {
        JSObject p = new JSObject();
        p.put("downloaded", done);
        p.put("total", total);
        p.put("percent", total > 0 ? Math.min(100, (int) (done * 100 / total)) : -1);
        notifyListeners("downloadProgress", p);
    }

    private HttpURLConnection open(String url, long rangeFrom) throws IOException {
        HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
        c.setInstanceFollowRedirects(true);   // github.com -> its download CDN (https -> https)
        c.setConnectTimeout(15000);
        c.setReadTimeout(30000);
        c.setUseCaches(false);
        c.setRequestProperty("Cache-Control", "no-cache");
        c.setRequestProperty("User-Agent", "PracticeManager-Android-Updater");
        if (rangeFrom > 0) c.setRequestProperty("Range", "bytes=" + rangeFrom + "-");
        return c;
    }

    private void sleepOrCancel(long ms) throws UpdateException {
        long end = System.currentTimeMillis() + ms;
        while (System.currentTimeMillis() < end) {
            if (cancelRequested) throw new UpdateException("CANCELLED", "Download cancelled");
            try { Thread.sleep(200); } catch (InterruptedException e) { Thread.currentThread().interrupt(); return; }
        }
    }

    // ------------------------------------------------------------ verification

    private PackageInfo installedInfo(int flags) throws PackageManager.NameNotFoundException {
        return getContext().getPackageManager().getPackageInfo(getContext().getPackageName(), flags);
    }

    @SuppressWarnings("deprecation")
    private static int signatureFlags() {
        return Build.VERSION.SDK_INT >= 28 ? PackageManager.GET_SIGNING_CERTIFICATES : PackageManager.GET_SIGNATURES;
    }

    @SuppressWarnings("deprecation")
    private static Set<String> signerDigests(PackageInfo info) throws Exception {
        Signature[] sigs = null;
        if (Build.VERSION.SDK_INT >= 28 && info.signingInfo != null) {
            sigs = info.signingInfo.getApkContentsSigners();
        }
        if (sigs == null || sigs.length == 0) sigs = info.signatures;
        Set<String> out = new HashSet<>();
        if (sigs != null) for (Signature s : sigs) out.add(hex(MessageDigest.getInstance("SHA-256").digest(s.toByteArray())));
        return out;
    }

    @SuppressWarnings("deprecation")
    private void verifyApk(File apk, long expectedCode) throws Exception {
        PackageManager pm = getContext().getPackageManager();
        PackageInfo archive = pm.getPackageArchiveInfo(apk.getAbsolutePath(), signatureFlags());
        if (archive == null) throw new UpdateException("INVALID_APK", "The downloaded file is not a valid Android app");
        if (!getContext().getPackageName().equals(archive.packageName)) {
            throw new UpdateException("INVALID_APK", "The download is a different app (" + archive.packageName + ")");
        }
        long code = PackageInfoCompat.getLongVersionCode(archive);
        if (code != expectedCode) throw new UpdateException("INVALID_APK", "The download is version " + code + ", expected " + expectedCode);
        long installed = PackageInfoCompat.getLongVersionCode(installedInfo(0));
        if (code <= installed) throw new UpdateException("NOT_NEWER", "This version is already installed");

        Set<String> theirs = signerDigests(archive);
        if (theirs.isEmpty() && Build.VERSION.SDK_INT >= 28) {
            PackageInfo legacy = pm.getPackageArchiveInfo(apk.getAbsolutePath(), PackageManager.GET_SIGNATURES);
            if (legacy != null) theirs = signerDigests(legacy);
        }
        Set<String> ours = signerDigests(installedInfo(signatureFlags()));
        if (theirs.isEmpty() || !theirs.equals(ours)) {
            throw new UpdateException("SIGNATURE_MISMATCH", "The update is not signed with the Practice Manager signing key");
        }
    }

    // ----------------------------------------------------------------- install

    @PluginMethod
    public void canInstall(PluginCall call) {
        JSObject r = new JSObject();
        r.put("allowed", installAllowed());
        call.resolve(r);
    }

    @SuppressWarnings("deprecation")
    private boolean installAllowed() {
        if (Build.VERSION.SDK_INT >= 26) return getContext().getPackageManager().canRequestPackageInstalls();
        return Settings.Secure.getInt(getContext().getContentResolver(), Settings.Secure.INSTALL_NON_MARKET_APPS, 0) == 1;
    }

    /** Opens "Install unknown apps" for this app (Android 8+), or Security settings before that. */
    @PluginMethod
    public void openInstallSettings(PluginCall call) {
        Intent i = Build.VERSION.SDK_INT >= 26
                ? new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:" + getContext().getPackageName()))
                : new Intent(Settings.ACTION_SECURITY_SETTINGS);
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        try {
            getContext().startActivity(i);
            call.resolve();
        } catch (Exception e) {
            call.reject("Could not open settings", "SETTINGS_UNAVAILABLE", e);
        }
    }

    /**
     * Re-checks the file (it must be our own verified download) and opens
     * Android's package installer. The result is seen when the app resumes: if
     * the installed versionCode is still the old one, the update screen stays.
     */
    @PluginMethod
    public void install(PluginCall call) {
        final String path = call.getString("path");
        final String sha256 = lower(call.getString("sha256"));
        final long versionCode = longArg(call, "versionCode");
        executor.execute(() -> {
            try {
                File apk = new File(path == null ? "" : path).getCanonicalFile();
                if (!apk.getPath().startsWith(updatesDir().getCanonicalPath() + File.separator) || !apk.isFile()) {
                    throw new UpdateException("INVALID_APK", "Unknown update file");
                }
                if (sha256 == null || !sha256.equals(fileSha256(apk))) {
                    //noinspection ResultOfMethodCallIgnored
                    apk.delete();
                    throw new UpdateException("CHECKSUM_MISMATCH", "The downloaded file failed the checksum check");
                }
                verifyApk(apk, versionCode);
                if (!installAllowed()) throw new UpdateException("INSTALL_PERMISSION_REQUIRED", "Allow Practice Manager to install apps");
                Uri uri = FileProvider.getUriForFile(getContext(), getContext().getPackageName() + ".fileprovider", apk);
                Intent i = new Intent(Intent.ACTION_VIEW);
                i.setDataAndType(uri, "application/vnd.android.package-archive");
                i.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
                try {
                    getContext().startActivity(i);
                    call.resolve();
                } catch (Exception e) {
                    call.reject("Could not open the Android installer", "INSTALLER_UNAVAILABLE", e);
                }
            } catch (UpdateException e) {
                call.reject(e.getMessage(), e.code);
            } catch (Exception e) {
                call.reject("Could not start the installation: " + e.getMessage(), "INSTALL_FAILED");
            }
        });
    }

    /** Removes downloads for versions already installed (or older). Keeps the one still needed. */
    @PluginMethod
    public void cleanup(PluginCall call) {
        executor.execute(() -> {
            int removed = 0;
            try {
                long installed = PackageInfoCompat.getLongVersionCode(installedInfo(0));
                File[] files = updatesDir().listFiles();
                if (files != null) for (File f : files) {
                    String n = f.getName();
                    long vc = -1;
                    try { vc = Long.parseLong(n.replaceAll("^pm-(\\d+)\\..*$", "$1")); } catch (NumberFormatException ignored) { }
                    if (vc <= installed && f.delete()) removed++;
                }
            } catch (Exception ignored) { }
            JSObject r = new JSObject();
            r.put("removed", removed);
            call.resolve(r);
        });
    }

    /** Coming back from Settings or the installer re-runs the web layer's check. */
    @Override
    protected void handleOnResume() {
        super.handleOnResume();
        notifyListeners("resume", new JSObject());
    }

    // --------------------------------------------------------------- utilities

    private static String fileSha256(File f) throws Exception {
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        try (InputStream in = new FileInputStream(f)) {
            byte[] buf = new byte[64 * 1024];
            int n;
            while ((n = in.read(buf)) != -1) md.update(buf, 0, n);
        }
        return hex(md.digest());
    }

    private static String hex(byte[] b) {
        StringBuilder s = new StringBuilder(b.length * 2);
        for (byte x : b) s.append(String.format(Locale.ROOT, "%02x", x));
        return s.toString();
    }

    /** JS numbers arrive as Integer, Long or Double - PluginCall.getLong() only accepts Long. */
    private static long longArg(PluginCall call, String name) {
        Object v = call.getData().opt(name);
        if (v instanceof Number) return ((Number) v).longValue();
        if (v instanceof String) {
            try { return Long.parseLong(((String) v).trim()); } catch (NumberFormatException ignored) { }
        }
        return 0L;
    }

    private static String lower(String s) { return s == null ? null : s.trim().toLowerCase(Locale.ROOT); }
    private static long mb(long bytes) { return Math.max(1, bytes / (1024 * 1024)); }

    private static String readSmall(File f) {
        if (!f.isFile() || f.length() > 256) return null;
        try (InputStream in = new FileInputStream(f)) {
            byte[] b = new byte[(int) f.length()];
            int n = in.read(b);
            return n <= 0 ? null : new String(b, 0, n, StandardCharsets.UTF_8).trim();
        } catch (IOException e) {
            return null;
        }
    }

    private static void writeSmall(File f, String s) throws IOException {
        try (OutputStream out = new FileOutputStream(f, false)) { out.write(s.getBytes(StandardCharsets.UTF_8)); }
    }
}
