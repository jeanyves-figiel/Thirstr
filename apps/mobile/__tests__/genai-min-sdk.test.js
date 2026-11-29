/* global test, expect */
// #346: Android release manifest merge must allow ML Kit GenAI (minSdk 26) on the app's minSdk 24.
const { apply, LIBS } = require('../plugins/with-genai-min-sdk');

test('adds tools namespace and overrideLibrary for the GenAI libraries', () => {
  const m = apply({ manifest: { $: { 'xmlns:android': 'http://schemas.android.com/apk/res/android' } } });
  expect(m.manifest.$['xmlns:tools']).toBe('http://schemas.android.com/tools');
  expect(m.manifest['uses-sdk'][0].$['tools:overrideLibrary'].split(',')).toEqual(LIBS);
});

test('keeps existing overrides and does not duplicate on re-run', () => {
  const m = { manifest: { $: {}, 'uses-sdk': [{ $: { 'tools:overrideLibrary': 'com.other.lib' } }] } };
  apply(apply(m));
  expect(m.manifest['uses-sdk'][0].$['tools:overrideLibrary']).toBe(['com.other.lib', ...LIBS].join(','));
});
