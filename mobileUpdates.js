/* Mandatory updates for the Android app (Capacitor). Does nothing anywhere
 * else: the browser and the Electron desktop app (desktopUpdates.js) are
 * untouched.
 *
 * Source of truth: a small manifest on GitHub Releases (see android/RELEASING.md)
 *   https://github.com/<owner>/<repo>/releases/download/android-latest/android-update.json
 *   { "versionCode": 2, "versionName": "1.0.1", "apkUrl": "...", "sha256": "...",
 *     "size": 4222078, "releaseNotes": "..." }
 *
 * Rules:
 *   - The app always opens straight away. Nothing is checked, shown or waited
 *     for at start-up (window.appVersionGate resolves at once).
 *   - The manifest is checked in the background at most once every 24 hours.
 *     The time of the last SUCCESSFUL check is stored on the device
 *     (localStorage). A check that fails (offline, GitHub unreachable) does not
 *     count: it is retried when the network comes back, or on the next
 *     opportunity (returning to the app, a 15-minute tick) no sooner than 15
 *     minutes later. Only one check runs at a time.
 *   - A higher published versionCode is remembered on the device and its APK is
 *     downloaded in the background (AppUpdaterPlugin runs all network and file
 *     work on its own thread; an interrupted download resumes, and a verified
 *     download is reused - the same version is never downloaded twice).
 *   - When the download is verified, the full-screen "Update Required" screen
 *     appears with a single Install action. No Later / Skip. It also appears at
 *     the next launch until the new version is installed.
 *   - If the download cannot be completed after repeated attempts, or the file
 *     fails verification, the same screen appears with the reason and an
 *     Update Now action (foreground download with progress).
 *   - The APK is checked against the manifest SHA-256 and, natively, against
 *     this app's package name, the published versionCode and this app's signing
 *     certificate, then handed to Android's own installer. Never silent.
 *   - Manual check (Profile > App updates, like the desktop app's "Check for
 *     updates"): window.pmUpdates.check() runs the SAME check at once, ignoring
 *     the 24-hour rule; it joins a check already running, and never starts a
 *     second download (it reports the one in progress). window.pmUpdates.status()
 *     and the 'pm-updates' window event feed the status shown on that card.
 */
import { Capacitor, registerPlugin } from '@capacitor/core';

const REPO = 'soudagarzaheera/Task-manager';
const MANIFEST_URL = `https://github.com/${REPO}/releases/download/android-latest/android-update.json`;
const APK_URL_PREFIX = `https://github.com/${REPO}/releases/download/`;

const CHECK_EVERY_MS = 24 * 60 * 60 * 1000;   // successful checks at most once a day
const RETRY_MS = 15 * 60 * 1000;              // after a failed check / download
const TICK_MS = 15 * 60 * 1000;               // looks whether something is due (no network unless it is)
const BOOT_DELAY_MS = 5000;                   // let the app finish opening first
const MAX_BACKGROUND_FAILURES = 3;            // then ask the employee (Update Now)
const STORE_KEY = 'pm.androidUpdate.v1';

const isAndroid = (() => {
  try { return Capacitor.isNativePlatform() && Capacitor.getPlatform() === 'android'; } catch (e) { return false; }
})();

// index.html waits for this before starting; it never waits for an update check.
window.appVersionGate = Promise.resolve();

if (isAndroid) setupUpdater();

function setupUpdater() {
  const Updater = registerPlugin('AppUpdater');

  /* ---------------- stored state ----------------
     lastCheck   time of the last successful manifest check (ms)
     lastAttempt time of the last attempt, successful or not (ms)
     release     the published release this device must install, or null
     failures    background download failures for release.sha256
     badSha      a published file that failed verification (not retried in the background) */
  const load = () => {
    try { return Object.assign({ lastCheck: 0, lastAttempt: 0, release: null, failures: 0, badSha: null }, JSON.parse(localStorage.getItem(STORE_KEY) || '{}')); }
    catch (e) { return { lastCheck: 0, lastAttempt: 0, release: null, failures: 0, badSha: null }; }
  };
  const state = load();
  const save = () => { try { localStorage.setItem(STORE_KEY, JSON.stringify(state)); } catch (e) { } };

  let installed = null;          // { versionCode, versionName } from Android
  let checking = null;           // in-flight manifest check (one at a time)
  let downloading = null;        // in-flight download (one at a time)
  let nextDownloadAt = 0;        // background download back-off
  let apkPath = null;            // verified download waiting to be installed
  let busy = false;              // employee-started install / download running
  let foreground = false;        // show download progress on screen
  let blocking = false;          // the Update Required screen is up
  let waitingForPermission = false;
  let checkFailed = false;       // the last check could not reach the server
  let progress = null;           // { downloaded, total, percent } of the running download

  /* Status for the Profile card: derived, never stored separately. */
  function statusName() {
    if (checking) return 'checking';
    if (downloading || (busy && !apkPath)) return 'downloading';
    if (state.release && apkPath) return 'ready';
    if (state.release && (lastError || state.badSha === state.release.sha256)) return 'failed';
    if (state.release) return 'available';
    if (checkFailed) return 'failed';
    return state.lastCheck ? 'up-to-date' : 'idle';
  }
  function emit() {
    try { window.dispatchEvent(new CustomEvent('pm-updates')); } catch (e) { }
  }

  /* ---------------- screen (only mounted when an update must be installed) ---------------- */
  const css = `
  .mu-veil{position:fixed;inset:0;z-index:2147483647;display:flex;align-items:center;justify-content:center;
    background:var(--paper,#afc29e);padding:max(24px,env(safe-area-inset-top)) 18px max(24px,env(safe-area-inset-bottom));
    font-family:var(--sans,system-ui);color:var(--ink,#3a4555);overflow:auto}
  .mu-veil[hidden]{display:none}
  .mu-card{width:min(440px,100%);background:var(--card,#fff);border:1px solid var(--rule,#DCE0D9);border-radius:var(--r,12px);
    box-shadow:0 10px 30px rgba(27,42,65,.18);padding:22px 20px}
  .mu-eyebrow{font-family:var(--mono,monospace);font-size:10px;letter-spacing:.14em;text-transform:uppercase;color:var(--ink-3,#56606b)}
  .mu-title{font-family:var(--serif,Georgia,serif);font-size:21px;font-weight:600;margin:6px 0 8px}
  .mu-text{font-size:14px;line-height:1.5;color:var(--ink-2,#234163)}
  .mu-vers{display:grid;grid-template-columns:auto 1fr;gap:4px 14px;margin:14px 0 4px;font-size:13.5px}
  .mu-vers[hidden]{display:none}
  .mu-vers dt{color:var(--ink-3,#56606b)} .mu-vers dd{margin:0;font-weight:600}
  .mu-notes{margin-top:12px;max-height:34vh;overflow:auto;white-space:pre-wrap;font-size:13px;line-height:1.45;
    background:var(--rule-2,#EDEFEA);border-radius:8px;padding:10px 12px}
  .mu-notes:empty{display:none}
  .mu-bar{height:8px;border-radius:4px;background:var(--rule-2,#EDEFEA);margin:16px 0 6px;overflow:hidden}
  .mu-bar>i{display:block;height:100%;width:0;background:var(--ink,#3a4555);transition:width .25s}
  .mu-meta{font-size:12.5px;color:var(--ink-3,#56606b)}
  .mu-prog[hidden],.mu-err[hidden]{display:none}
  .mu-err{margin-top:12px;font-size:13px;color:var(--red,#A4243B)}
  .mu-actions{display:flex;flex-direction:column;gap:8px;margin-top:18px}
  .mu-actions:empty{display:none}
  .mu-btn{appearance:none;border:0;border-radius:10px;padding:13px 16px;font:600 15px var(--sans,system-ui);
    background:var(--ink,#3a4555);color:#fff;cursor:pointer}
  .mu-btn.ghost{background:transparent;color:var(--ink,#3a4555);border:1px solid var(--rule,#DCE0D9)}
  .mu-btn:disabled{opacity:.55}`;
  let veil = null;
  const $ = s => veil.querySelector(s);

  function build() {
    if (veil) return;
    const style = document.createElement('style');
    style.textContent = css;
    document.head.appendChild(style);
    veil = document.createElement('div');
    veil.className = 'mu-veil';
    veil.hidden = true;
    veil.setAttribute('role', 'alertdialog');
    veil.setAttribute('aria-modal', 'true');
    veil.innerHTML =
      '<div class="mu-card"><div class="mu-eyebrow">Practice Manager</div>' +
      '<div class="mu-title"></div><div class="mu-text"></div>' +
      '<dl class="mu-vers" hidden><dt>Installed</dt><dd class="mu-cur"></dd><dt>Latest</dt><dd class="mu-new"></dd></dl>' +
      '<div class="mu-prog" hidden><div class="mu-bar"><i></i></div><div class="mu-meta"></div></div>' +
      '<div class="mu-err" hidden></div><div class="mu-notes"></div><div class="mu-actions"></div></div>';
  }
  function mount() {
    build();
    if (!veil.isConnected) document.body.appendChild(veil);
    // Nothing behind the screen can be reached by touch, keyboard or screen reader.
    Array.from(document.body.children).forEach(el => { if (el !== veil) el.inert = true; });
    veil.hidden = false;
    blocking = true;
  }
  function unmount() {
    blocking = false;
    if (!veil) return;
    veil.hidden = true;
    Array.from(document.body.children).forEach(el => { if (el !== veil) el.inert = false; });
  }

  /* All text is set as text, never HTML (release notes come from the server). */
  function show({ title, text = '', error = '', versions = false, notes = '', progress = null, actions = [] }) {
    if (!document.body) return;
    mount();
    const r = state.release;
    $('.mu-title').textContent = title;
    $('.mu-text').textContent = text;
    $('.mu-err').textContent = error; $('.mu-err').hidden = !error;
    $('.mu-vers').hidden = !(versions && r);
    if (versions && r) {
      $('.mu-cur').textContent = installed ? installed.versionName + ' (' + installed.versionCode + ')' : '-';
      $('.mu-new').textContent = r.versionName + ' (' + r.versionCode + ')';
    }
    $('.mu-notes').textContent = notes;
    $('.mu-prog').hidden = !progress;
    if (progress) {
      $('.mu-bar > i').style.width = (progress.percent >= 0 ? progress.percent : 0) + '%';
      $('.mu-meta').textContent = progress.label;
    }
    const box = $('.mu-actions');
    box.textContent = '';
    actions.forEach(a => {
      const b = document.createElement('button');
      b.className = 'mu-btn' + (a.ghost ? ' ghost' : '');
      b.textContent = a.label;
      b.addEventListener('click', a.run);
      box.appendChild(b);
    });
  }

  const mb = n => (n / 1048576).toFixed(1) + ' MB';

  // The last failure stays on screen until the employee tries again.
  let lastError = '';
  function showRequired(error) {
    if (!state.release) return;
    if (error !== undefined) lastError = error;
    show({
      title: 'Update Required',
      text: apkPath
        ? 'A new version of Practice Manager has been downloaded. Install it to continue using the app.'
        : 'A new version of Practice Manager is available. You need to install it to continue using the app.',
      error: lastError, versions: true, notes: state.release.releaseNotes || '',
      actions: [{ label: apkPath ? 'Install update' : 'Update Now', run: startUpdate }]
    });
  }

  /* ---------------- manifest check (background, once a day) ---------------- */
  function parseManifest(text) {
    let m;
    try { m = JSON.parse(text); } catch (e) { throw Object.assign(new Error('bad manifest'), { code: 'BAD_MANIFEST' }); }
    const ok = m && Number.isInteger(m.versionCode) && m.versionCode > 0 &&
      typeof m.versionName === 'string' && /^[0-9a-f]{64}$/i.test(m.sha256 || '') &&
      typeof m.apkUrl === 'string' && m.apkUrl.startsWith(APK_URL_PREFIX) &&
      (m.size === undefined || (Number.isInteger(m.size) && m.size > 0));
    if (!ok) throw Object.assign(new Error('bad manifest'), { code: 'BAD_MANIFEST' });
    return {
      versionCode: m.versionCode, versionName: m.versionName, apkUrl: m.apkUrl,
      sha256: m.sha256.toLowerCase(), size: m.size || 0, releaseNotes: String(m.releaseNotes || '').slice(0, 4000)
    };
  }

  const checkDue = () => Date.now() - (state.lastCheck || 0) >= CHECK_EVERY_MS || state.lastCheck > Date.now();

  /* Automatic check, only when due. reason "online": the network just came
     back - retry a failed check at once. */
  function maybeCheck(reason) {
    if (checking || busy || !installed || !checkDue()) return checking;
    if (reason !== 'online' && state.lastAttempt && Date.now() - state.lastAttempt < RETRY_MS && Date.now() >= state.lastAttempt) return null;
    if (navigator.onLine === false) return null;                 // the 'online' event retries
    return runCheck();
  }

  /* The one manifest check, used by the automatic schedule and by the manual
     button. Resolves true when the server answered, false when it could not be
     reached. Only one runs at a time (a second caller gets the same promise). */
  function runCheck() {
    if (checking) return checking;
    checking = (async () => {
      state.lastAttempt = Date.now(); save();
      let latest = null;
      try {
        const { text } = await Updater.fetchText({ url: MANIFEST_URL + '?t=' + Date.now() });
        latest = parseManifest(text);
      } catch (e) {
        if (!(e && e.code === 'NOT_FOUND')) { checkFailed = true; return false; }   // not counted, retried later
      }
      checkFailed = false;
      state.lastCheck = Date.now();
      state.latest = latest ? { versionCode: latest.versionCode, versionName: latest.versionName } : null;
      if (latest && latest.versionCode > installed.versionCode) {
        const r = state.release;
        if (!r || r.versionCode !== latest.versionCode || r.sha256 !== latest.sha256) {
          state.release = latest; state.failures = 0; apkPath = null; lastError = ''; nextDownloadAt = 0;
        } else {
          state.release = latest;                                // same file; refresh notes
        }
      } else {
        state.release = null; state.failures = 0; apkPath = null; lastError = '';
        if (blocking && !busy) unmount();
        Updater.cleanup().catch(() => { });
      }
      save();
      if (state.release) prepare();
      return true;
    })().catch(() => { checkFailed = true; return false; }).finally(() => { checking = null; emit(); });
    emit();
    return checking;
  }

  /* Manual "Check for updates". Outcomes:
       'up-to-date'  no newer version
       'available'   newer version found - downloading in the background
       'downloading' a download was already running (not restarted)
       'ready'       already downloaded - the Update Required screen is shown
       'failed'      the server could not be reached */
  async function manualCheck() {
    if (!installed) { try { await refreshInstalled(); } catch (e) { return 'failed'; } }
    if (downloading || (busy && !apkPath)) return 'downloading';
    const ok = await runCheck();
    if (!ok) return 'failed';
    if (!state.release) return 'up-to-date';
    if (apkPath) { if (!busy) showRequired(); return 'ready'; }
    if (downloading) return 'available';
    nextDownloadAt = 0;                                          // the employee asked: try now
    if (state.badSha === state.release.sha256) { if (!busy) showRequired(lastError || ERRORS.INVALID_APK); return 'failed'; }
    prepare();
    return apkPath ? 'ready' : 'available';
  }

  /* ---------------- background download ---------------- */
  const ERRORS = {
    NETWORK_ERROR: 'The download was interrupted. Check the internet connection and try again - it will continue where it stopped.',
    INSUFFICIENT_STORAGE: null,                         // uses the native message (how much is needed)
    CHECKSUM_MISMATCH: 'The downloaded file was damaged (checksum check failed) and was deleted. Please try again.',
    CORRUPT_DOWNLOAD: 'The downloaded file was incomplete and was deleted. Please try again.',
    INVALID_APK: 'The downloaded file is not a valid Practice Manager update. Please contact your administrator.',
    SIGNATURE_MISMATCH: 'The update is not signed by Practice Manager and was not installed. Please contact your administrator.',
    NOT_FOUND: 'The update file is not available on the server yet. Please try again shortly.',
    CANCELLED: 'Download cancelled.',
    INSTALLER_UNAVAILABLE: 'Android could not open its installer. Please try again.'
  };
  const errorText = e => (e && ERRORS[e.code]) || (e && e.message) || 'Something went wrong. Please try again.';
  const VERIFY_FAILED = ['INVALID_APK', 'SIGNATURE_MISMATCH'];

  /* Downloads (or re-uses a verified download of) the release. Resolves true
     when the APK is ready. Only one download at a time. */
  function download() {
    const r = state.release;
    if (!r) return Promise.resolve(false);
    if (apkPath) return Promise.resolve(true);
    if (!downloading) {
      progress = { downloaded: 0, total: r.size || 0, percent: 0 };
      downloading = Updater.download({ url: r.apkUrl, sha256: r.sha256, size: r.size, versionCode: r.versionCode })
        .then(({ path }) => {
          if (!state.release || state.release.sha256 !== r.sha256) return false;   // a newer release replaced it meanwhile
          apkPath = path; state.failures = 0; lastError = ''; save();
          return true;
        })
        .finally(() => { downloading = null; progress = null; emit(); });
      emit();
    }
    return downloading;
  }

  /* Background: never shows progress; shows the Install screen once ready. */
  function prepare() {
    const r = state.release;
    if (!r || busy || downloading) return;
    if (apkPath) { if (!blocking) showRequired(); return; }
    if (state.badSha === r.sha256) { if (!blocking) showRequired(lastError || ERRORS.INVALID_APK); return; }
    if (Date.now() < nextDownloadAt || navigator.onLine === false) return;
    download().then(ok => { if (ok && !busy) showRequired(''); }).catch(e => {
      const code = e && e.code;
      if (code === 'NOT_NEWER') { state.release = null; save(); unmount(); Updater.cleanup().catch(() => { }); return; }
      if (code === 'DOWNLOAD_IN_PROGRESS') { nextDownloadAt = Date.now() + 60000; return; }
      if (VERIFY_FAILED.includes(code)) { state.badSha = r.sha256; save(); if (!busy) showRequired(errorText(e)); return; }
      state.failures = (state.failures || 0) + 1; save();
      lastError = errorText(e);
      nextDownloadAt = Date.now() + RETRY_MS;
      // Keep the update mandatory: after repeated failures (or no storage), ask the employee.
      if ((code === 'INSUFFICIENT_STORAGE' || state.failures >= MAX_BACKGROUND_FAILURES) && !busy) showRequired(errorText(e));
    });
  }

  /* ---------------- install (employee-started) ---------------- */
  let lastEmit = 0;
  function onProgress(p) {
    progress = p;
    if (Date.now() - lastEmit > 500) { lastEmit = Date.now(); emit(); }   // Profile card status
    if (!foreground || !busy || !state.release) return;          // background downloads stay silent
    const label = p.total > 0 ? p.percent + '% · ' + mb(p.downloaded) + ' of ' + mb(p.total) : mb(p.downloaded);
    show({
      title: 'Downloading update…', text: 'Practice Manager ' + state.release.versionName + '. Keep the app open.',
      versions: true, progress: { percent: p.percent, label },
      actions: [{ label: 'Cancel download', ghost: true, run: () => Updater.cancelDownload() }]
    });
  }

  async function startUpdate() {
    if (busy || !state.release) return;
    busy = true; foreground = true;
    const r = state.release;
    lastError = '';
    try {
      if (!apkPath) {
        onProgress({ downloaded: 0, total: r.size, percent: 0 });
        if (state.badSha === r.sha256) { state.badSha = null; save(); }   // the employee asked to try again
        if (!(await download())) throw Object.assign(new Error('The update changed - please try again.'), { code: 'RETRY' });
      }
      const { allowed } = await Updater.canInstall();
      if (!allowed) { busy = false; foreground = false; askPermission(); return; }
      show({ title: 'Installing…', text: 'Confirm the installation on the Android screen. Your data and sign-in are kept.', versions: true });
      await Updater.install({ path: apkPath, sha256: r.sha256, versionCode: r.versionCode });
      // The outcome is seen on return (resume): still the old version -> this screen again.
    } catch (e) {
      busy = false; foreground = false;
      if (e && e.code === 'INSTALL_PERMISSION_REQUIRED') { askPermission(); return; }
      if (e && ['CHECKSUM_MISMATCH', 'INVALID_APK', 'SIGNATURE_MISMATCH', 'CORRUPT_DOWNLOAD'].includes(e.code)) apkPath = null;
      if (e && VERIFY_FAILED.includes(e.code)) { state.badSha = r.sha256; save(); }
      if (e && e.code === 'NOT_NEWER') { apkPath = null; state.release = null; save(); unmount(); return; }
      showRequired(errorText(e));
      return;
    }
    busy = false; foreground = false;
  }

  function askPermission() {
    waitingForPermission = true;
    show({
      title: 'Allow installing the update',
      text: 'Android needs your permission for Practice Manager to install its update. Tap Open settings, turn on "Allow from this source", then come back.',
      versions: true,
      actions: [
        { label: 'Open settings', run: () => Updater.openInstallSettings().catch(() => { }) },
        { label: 'Continue', ghost: true, run: () => { waitingForPermission = false; startUpdate(); } }
      ]
    });
  }

  /* ---------------- start-up and triggers ---------------- */
  async function refreshInstalled() {
    installed = await Updater.getInstalledVersion();
    // The pending release is installed now (or a newer one was): forget it.
    if (state.release && state.release.versionCode <= installed.versionCode) {
      state.release = null; state.failures = 0; state.badSha = null; apkPath = null; lastError = '';
      save();
      unmount();
      Updater.cleanup().catch(() => { });
    }
    emit();
  }

  /* For the Profile > App updates card (index.html). */
  window.pmUpdates = {
    status: () => ({
      state: statusName(),
      installed: installed ? { versionCode: installed.versionCode, versionName: installed.versionName } : null,
      latest: state.release ? { versionCode: state.release.versionCode, versionName: state.release.versionName } : (state.latest || null),
      lastCheck: state.lastCheck || 0,
      progress: progress ? Object.assign({}, progress) : null,
      error: lastError || ''
    }),
    check: manualCheck,
    install: () => { if (state.release) { if (apkPath) startUpdate(); else showRequired(); } }
  };

  async function boot() {
    try { await refreshInstalled(); } catch (e) { return; }
    if (state.release) prepare();      // known update: re-uses the verified download -> Install screen
    maybeCheck('startup');
  }

  Updater.addListener('downloadProgress', onProgress);
  Updater.addListener('resume', async () => {
    if (waitingForPermission) {
      const { allowed } = await Updater.canInstall().catch(() => ({ allowed: false }));
      if (allowed) { waitingForPermission = false; startUpdate(); }
      return;
    }
    if (busy) return;
    try { await refreshInstalled(); } catch (e) { return; }
    if (state.release) { if (blocking) showRequired(); else prepare(); }   // back from the installer without installing
    maybeCheck('resume');
  });
  window.addEventListener('online', () => {
    if (!installed || busy) return;
    nextDownloadAt = 0;
    if (state.release && !apkPath) prepare();
    maybeCheck('online');
  });
  setInterval(() => {
    if (!installed || busy || document.visibilityState !== 'visible') return;
    if (state.release && !apkPath) prepare();
    maybeCheck('tick');
  }, TICK_MS);

  // A known, already-downloaded update is shown as soon as the page is ready;
  // everything else waits until the app has finished opening.
  const start = () => {
    refreshInstalled().catch(() => { });                         // local only - for the Profile card
    setTimeout(boot, state.release ? 0 : BOOT_DELAY_MS);
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start, { once: true }); else start();
}
