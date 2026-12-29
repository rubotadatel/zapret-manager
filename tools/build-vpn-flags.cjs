// Optional asset rebuild. Install flag-icons@7.3.2 and @resvg/resvg-js@2.6.2 in a build folder.
// Run this script with NODE_PATH set to that folder's node_modules.
const fs = require('node:fs');
const path = require('node:path');
const { Resvg } = require('@resvg/resvg-js');
const output = path.join(__dirname, '..');
const sources = path.dirname(require.resolve('flag-icons/package.json'));
const flags = path.join(sources, 'flags', '4x3');
const en = new Intl.DisplayNames(['en'], {type: 'region'});
const ru = new Intl.DisplayNames(['ru'], {type: 'region'});
const icons = {};
for (const file of fs.readdirSync(flags).sort()) {
  if (!/^[a-z]{2}\.svg$/.test(file)) continue;
  const code = file.slice(0, 2).toUpperCase();
  const svg = fs.readFileSync(path.join(flags, file));
  const png = new Resvg(svg, {fitTo:{mode:'width', value:80}, font:{loadSystemFonts:false}}).render();
  icons[code] = [en.of(code), ru.of(code), png.asPng().toString('base64')];
}
fs.writeFileSync(path.join(output, 'VpnFlags.json'), JSON.stringify(icons, null, 1) + '\n');
fs.writeFileSync(path.join(output, 'FlagIcons.NOTICE.txt'),
  'flag-icons 7.3.2 · https://github.com/lipis/flag-icons\n\n' + fs.readFileSync(path.join(sources, 'LICENSE'), 'utf8'));
console.log('Packaged flag count:', Object.keys(icons).length);
