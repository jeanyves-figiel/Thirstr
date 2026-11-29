// F-24 (#346): ML Kit GenAI Prompt (Gemini Nano) declares minSdk 26; the app's minSdk is 24, so the
// Android release manifest merge failed (device matrix, 2026-11-29). Nano only exists on recent
// phones anyway: allow the library on 24/25 and guard every call in ThirstrAskModule (SDK_INT >= 26),
// so Android 7 phones fall back to the phrase grammar (R-24.3) instead of losing the build.
const { withAndroidManifest } = require('expo/config-plugins');

const LIBS = ['com.google.mlkit.genai.prompt', 'com.google.mlkit.genai.common'];

function apply(manifest) {
  const root = manifest.manifest;
  root.$ = { ...root.$, 'xmlns:tools': 'http://schemas.android.com/tools' };
  const sdk = (root['uses-sdk'] ??= [{ $: {} }])[0];
  sdk.$ = sdk.$ ?? {};
  const cur = (sdk.$['tools:overrideLibrary'] ?? '').split(',').map((s) => s.trim()).filter(Boolean);
  sdk.$['tools:overrideLibrary'] = [...new Set([...cur, ...LIBS])].join(',');
  return manifest;
}

module.exports = function withGenaiMinSdk(config) {
  return withAndroidManifest(config, (cfg) => {
    cfg.modResults = apply(cfg.modResults);
    return cfg;
  });
};
module.exports.apply = apply;
module.exports.LIBS = LIBS;
