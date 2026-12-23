// Renders Resources/AppIcon.svg into the app icon set. Run
// `npm run build:app-icon` after an edit and commit the PNGs.
import { Resvg } from '@resvg/resvg-js';
import { readFile, writeFile } from 'node:fs/promises';

const RESOURCES = new URL('../Resources/', import.meta.url);
const ICON_SET = new URL('Assets.xcassets/AppIcon.appiconset/', RESOURCES);

// Apple's macOS icon grid: an 824 px tile and its shadow on a 1024 px canvas.
// macOS 15 and earlier draw the canvas as it is, so a tile without the margin
// looks larger than every other icon.
const CANVAS = 1024;
const TILE = 824;
const MARGIN = (CANVAS - TILE) / 2;

const artwork = (await readFile(new URL('AppIcon.svg', RESOURCES), 'utf8'))
  .replace(/^<svg[^>]*>|<\/svg>\s*$/g, '');

const svg = `
<svg xmlns="http://www.w3.org/2000/svg" width="${CANVAS}" height="${CANVAS}">
  <filter id="shadow" x="-10%" y="-10%" width="120%" height="125%">
    <feDropShadow dx="0" dy="12" stdDeviation="14" flood-color="#000" flood-opacity="0.3"/>
  </filter>
  <g filter="url(#shadow)">
    <g transform="translate(${MARGIN} ${MARGIN}) scale(${TILE / CANVAS})">${artwork}</g>
  </g>
</svg>`;

for (const points of [16, 32, 128, 256, 512]) {
  for (const [scale, suffix] of [[1, ''], [2, '@2x']]) {
    const png = new Resvg(svg, { fitTo: { mode: 'width', value: points * scale } }).render().asPng();
    await writeFile(new URL(`icon_${points}x${points}${suffix}.png`, ICON_SET), png);
  }
}
