const fs = require('node:fs');
const path = require('node:path');
const [tool, root, outDir] = process.argv.slice(2);
const { bundleArkTS } = require(tool);

async function main() {
  const result = await bundleArkTS({
    input: { root, filename: path.join(root, 'app-harmony', 'index.uts'), paths: {} },
    output: { outDir, outFilename: 'Bridge.ets', extname: 'ets', package: '@uni_modules/newim-session', isPlugin: true },
  });
  if (result.error || !fs.existsSync(path.join(outDir, 'Bridge.ets'))) {
    throw result.error ?? new Error('UTS Harmony compilation did not produce ArkTS');
  }
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
