// Expo default preset. Tests only: turn import() into require() so libraries that load optional
// parts lazily (ts-mls 2.x post-quantum suites: @hpke/hybridkem-x-wing, @noble/post-quantum) run
// under Jest without --experimental-vm-modules. Metro bundles import() itself (EN-24).
module.exports = function (api) {
  api.cache(true);
  return {
    presets: ['babel-preset-expo'],
    env: { test: { plugins: ['dynamic-import-node'] } },
  };
};
