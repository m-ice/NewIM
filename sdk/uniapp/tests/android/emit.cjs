const fs = require('node:fs');
const path = require('node:path');
const [tool, root, outDir] = process.argv.slice(2);
const { bundleKotlin } = require(tool);

async function main() {
  const filename = path.join(root, 'app-android', 'index.uts');
  const result = await bundleKotlin({
    input: { root, filename, paths: {} },
    output: {
      outDir, outFilename: 'index.kt', extname: 'kt', package: 'uts.sdk.modules.newimSession',
      isPlugin: true, isApp: true, public: true,
    },
  });
  if (result.error || !fs.existsSync(path.join(outDir, 'index.kt'))) {
    throw result.error ?? new Error('UTS Android compilation did not produce Kotlin');
  }
}
main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
