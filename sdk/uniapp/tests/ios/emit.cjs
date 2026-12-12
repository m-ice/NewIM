const fs = require('node:fs');
const path = require('node:path');
const [tool, root, outDir] = process.argv.slice(2);
const { bundleSwift } = require(tool);

async function main() {
  const filename = path.join(root, 'app-ios', 'index.uts');
  const result = await bundleSwift({
    input: { root, filename, paths: {} },
    output: {
      outDir, outFilename: 'Bridge.swift', extname: 'swift', package: 'NewIMUniAppProbe',
      isPlugin: true, public: true, imports: ['Foundation'],
    },
  });
  if (result.error || !fs.existsSync(path.join(outDir, 'Bridge.swift'))) {
    throw result.error ?? new Error('UTS iOS compilation did not produce Swift');
  }
}
main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
