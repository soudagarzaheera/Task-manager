#!/usr/bin/env node
/* Publishes a signed Android APK as a mandatory update (see android/RELEASING.md).
 *
 *   node scripts/publish-android.mjs --apk android/app/release/app-release.apk --notes notes.txt
 *   node scripts/publish-android.mjs --apk ... --notes "Fixes attendance on Android 15" --dry-run
 *
 * Steps (stops at the first failure; nothing is published until all checks pass):
 *   1. Reads versionCode / versionName / package from output-metadata.json
 *      next to the APK (Android Studio and Gradle write it with every build).
 *   2. apksigner: the APK verifies and is signed with the production
 *      certificate (the one every installed copy has) - a debug or wrongly
 *      signed APK is refused, it could never install over the existing app.
 *   3. versionCode is higher than the one currently published.
 *   4. GitHub release  android-v<versionName>  (pre-release, never "Latest", so
 *      the desktop updater can never pick it) with Practice-Manager-<versionName>.apk.
 *   5. Only then android-update.json on the  android-latest  release is
 *      replaced - that switch is what makes every phone require the update.
 * Needs: GitHub CLI (gh) signed in with write access, Android SDK build-tools.
 */
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const REPO = "soudagarzaheera/Task-manager";
const PACKAGE = "com.fynalliance.practicemanager";
// SHA-256 of the production signing certificate (CN=Fynalliance Advisors).
// Public information - it is printed by `apksigner verify --print-certs`.
const PRODUCTION_CERT_SHA256 = "3854c3cd7792bcd5a16a78139ec67246207bfdaa9506f82d92f12657a9ff78fd";
const CHANNEL_TAG = "android-latest";
const MANIFEST = "android-update.json";
const MANIFEST_URL = `https://github.com/${REPO}/releases/download/${CHANNEL_TAG}/${MANIFEST}`;

const fail = (msg) => { console.error("\n✖ " + msg); process.exit(1); };
const step = (msg) => console.log("• " + msg);

function args() {
  const out = { dryRun: false };
  const a = process.argv.slice(2);
  for (let i = 0; i < a.length; i++) {
    if (a[i] === "--apk") out.apk = a[++i];
    else if (a[i] === "--notes") out.notes = a[++i];
    else if (a[i] === "--dry-run") out.dryRun = true;
    else fail("Unknown argument " + a[i]);
  }
  if (!out.apk) fail("Usage: node scripts/publish-android.mjs --apk <signed release APK> [--notes <file|text>] [--dry-run]");
  return out;
}

function findApksigner() {
  const roots = [process.env.ANDROID_HOME, process.env.ANDROID_SDK_ROOT];
  try {
    const lp = fs.readFileSync(path.join("android", "local.properties"), "utf8").match(/^sdk\.dir=(.*)$/m);
    if (lp) roots.push(lp[1].replace(/\\:/g, ":").replace(/\\\\/g, "\\").trim());
  } catch { /* no local.properties */ }
  if (process.platform === "win32") roots.push(path.join(os.homedir(), "AppData", "Local", "Android", "Sdk"));
  for (const root of roots.filter(Boolean)) {
    const bt = path.join(root, "build-tools");
    if (!fs.existsSync(bt)) continue;
    const versions = fs.readdirSync(bt).sort((x, y) => y.localeCompare(x, undefined, { numeric: true }));
    for (const v of versions) {
      const f = path.join(bt, v, process.platform === "win32" ? "apksigner.bat" : "apksigner");
      if (fs.existsSync(f)) return f;
    }
  }
  fail("apksigner not found - install Android SDK build-tools or set ANDROID_HOME.");
}

function run(cmd, argv, opts = {}) {
  const viaShell = cmd.endsWith(".bat");   // Windows .bat needs a shell: quote paths with spaces
  const q = (s) => (viaShell ? `"${s}"` : s);
  return execFileSync(q(cmd), argv.map(q), { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], shell: viaShell, ...opts });
}

async function publishedVersionCode() {
  const res = await fetch(MANIFEST_URL + "?t=" + Date.now(), { redirect: "follow", cache: "no-store" });
  if (res.status === 404) return 0;
  if (!res.ok) fail(`Could not read the current ${MANIFEST} (HTTP ${res.status}).`);
  const m = await res.json();
  return Number(m.versionCode) || 0;
}

async function main() {
  const opt = args();
  const apk = path.resolve(opt.apk);
  if (!fs.existsSync(apk)) fail("APK not found: " + apk);

  // 1. Version from the build output
  const metaFile = path.join(path.dirname(apk), "output-metadata.json");
  if (!fs.existsSync(metaFile)) fail("output-metadata.json not found next to the APK - publish the APK straight from the build folder.");
  const meta = JSON.parse(fs.readFileSync(metaFile, "utf8"));
  const el = (meta.elements || []).find((e) => e.outputFile === path.basename(apk)) || (meta.elements || [])[0];
  if (!el) fail("output-metadata.json lists no APK.");
  const versionCode = Number(el.versionCode), versionName = String(el.versionName || "");
  if (meta.applicationId !== PACKAGE) fail(`APK package is ${meta.applicationId}, expected ${PACKAGE}.`);
  if (meta.variantName !== "release") fail(`This is a ${meta.variantName} build - publish a signed release build.`);
  if (!Number.isInteger(versionCode) || versionCode < 1) fail("Invalid versionCode in output-metadata.json.");
  if (!/^\d+(\.\d+){1,3}$/.test(versionName)) fail(`versionName "${versionName}" must look like 1.0.2`);
  step(`APK ${path.basename(apk)}: ${PACKAGE} ${versionName} (versionCode ${versionCode})`);

  // 2. Signature
  let certs;
  try { certs = run(findApksigner(), ["verify", "--print-certs", apk]); }
  catch (e) { fail("apksigner could not verify the APK - it is unsigned or damaged.\n" + (e.stderr || e.message)); }
  const signers = [...certs.matchAll(/certificate SHA-256 digest:\s*([0-9a-f]{64})/gi)].map((m) => m[1].toLowerCase());
  if (signers.length !== 1 || signers[0] !== PRODUCTION_CERT_SHA256) {
    fail(`APK is signed with ${signers.join(", ") || "no certificate"}, not the production key (${PRODUCTION_CERT_SHA256}).\n` +
      "Build it with Build > Generate Signed App Bundle / APK using the existing Practice Manager keystore.");
  }
  step("Signed with the production certificate");

  // 3. Newer than what is published
  const current = await publishedVersionCode();
  if (versionCode <= current) fail(`versionCode ${versionCode} is not higher than the published ${current}. Raise versionCode in android/app/build.gradle and rebuild.`);
  step(`Published versionCode is ${current || "none"} -> ${versionCode}`);

  const bytes = fs.readFileSync(apk);
  const sha256 = createHash("sha256").update(bytes).digest("hex");
  const tag = `android-v${versionName}`;
  const assetName = `Practice-Manager-${versionName}.apk`;
  const notes = opt.notes && fs.existsSync(opt.notes) ? fs.readFileSync(opt.notes, "utf8").trim() : (opt.notes || "").trim();
  const manifest = {
    versionCode, versionName,
    apkUrl: `https://github.com/${REPO}/releases/download/${tag}/${assetName}`,
    sha256, size: bytes.length,
    releaseNotes: notes.slice(0, 4000),
    publishedAt: new Date().toISOString()
  };
  step(`SHA-256 ${sha256}, ${bytes.length} bytes`);

  const work = fs.mkdtempSync(path.join(os.tmpdir(), "pm-android-"));
  const assetPath = path.join(work, assetName), manifestPath = path.join(work, MANIFEST), notesPath = path.join(work, "notes.md");
  fs.copyFileSync(apk, assetPath);
  fs.writeFileSync(manifestPath, JSON.stringify(manifest, null, 2) + "\n");
  fs.writeFileSync(notesPath, `Android ${versionName} (versionCode ${versionCode}) - mandatory update.\n\n${notes}\n\nSHA-256: \`${sha256}\`\n`);
  if (opt.dryRun) { console.log("\nDry run - nothing published. Manifest would be:\n" + JSON.stringify(manifest, null, 2)); return; }

  const gh = (...a) => run("gh", ["--repo", REPO, ...a]);
  try { gh("auth", "status"); } catch { fail("GitHub CLI is not signed in - run: gh auth login"); }

  // 4. Versioned release with the APK (pre-release: never the desktop "Latest")
  try { gh("release", "view", tag); fail(`Release ${tag} already exists - use a new versionName.`); } catch (e) { if (e.status === undefined) throw e; }
  gh("release", "create", tag, assetPath, "--prerelease", "--latest=false", "--title", `Android ${versionName}`, "--notes-file", notesPath);
  const uploaded = JSON.parse(gh("release", "view", tag, "--json", "assets")).assets.find((a) => a.name === assetName);
  if (!uploaded || uploaded.size !== bytes.length) fail(`Upload check failed for ${assetName} - ${tag} was created but phones are NOT switched to it yet.`);
  step(`Created ${tag} with ${assetName}`);

  // 5. Switch phones to it: replace the manifest on the update channel
  let channelExists = true;
  try { gh("release", "view", CHANNEL_TAG); } catch { channelExists = false; }
  if (!channelExists) {
    gh("release", "create", CHANNEL_TAG, "--prerelease", "--latest=false", "--title", "Android update channel",
      "--notes", "Holds android-update.json - the Android app reads it to find its mandatory update. Do not delete.");
  }
  gh("release", "upload", CHANNEL_TAG, manifestPath, "--clobber");
  step(`${CHANNEL_TAG}/${MANIFEST} now points at ${versionName}`);

  for (let i = 0; i < 6; i++) {
    if (await publishedVersionCode() === versionCode) { console.log(`\n✔ Published. Every Android app below versionCode ${versionCode} now has to update.`); return; }
    await new Promise((r) => setTimeout(r, 5000));
  }
  console.log("\n! Published, but GitHub still serves the previous manifest - it usually updates within a few minutes.");
}

main().catch((e) => fail(e.stack || String(e)));
