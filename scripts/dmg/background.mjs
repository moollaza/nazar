// Draws the picture behind the icons in the DMG window: nazar charms that all
// look at the Applications folder. Run `npm run build:dmg-background` after an
// edit and commit both PNGs.
import { Resvg } from '@resvg/resvg-js';
import { writeFile } from 'node:fs/promises';

// Icon centres in points, as placed by build.sh.
const ICON_Y = 220;
const FOLDER_X = 480;

// Larger than the 640 x 412 pt window content, so that a window dragged bigger
// has no bare strip. Finder shows no scroll bars for it.
const WIDTH = 1440;
const HEIGHT = 900;

const CHARMS = [
  { x: 44, y: 62, r: 13 },
  { x: 124, y: 110, r: 16 },
  { x: 224, y: 78, r: 25 },
  { x: 322, y: 48, r: 11 },
  { x: 398, y: 112, r: 14 },
  { x: 494, y: 66, r: 18 },
  { x: 588, y: 102, r: 15 },
];

// Ring sizes, colours and highlight follow Resources/AppIcon.svg.
function charm({ x, y, r }) {
  const distance = Math.hypot(FOLDER_X - x, ICON_Y - y);
  const gazeX = (FOLDER_X - x) / distance;
  const gazeY = (ICON_Y - y) / distance;
  const ring = (radius, shift, fill) =>
    `<circle cx="${x + gazeX * r * shift}" cy="${y + gazeY * r * shift}" r="${r * radius}" fill="${fill}"/>`;

  return `
    <path d="M${x} 0V${y - r}" stroke="#6F8FD0" stroke-width="1.2"/>
    <g filter="url(#shadow)">${ring(1, 0, '#0B37C6')}</g>
    ${ring(0.703, 0.07, '#F8FAFC')}
    ${ring(0.459, 0.17, '#38BDF8')}
    ${ring(0.244, 0.25, '#0F172A')}
    <circle cx="${x - r * 0.326}" cy="${y - r * 0.657}" r="${r * 0.115}" fill="#fff" opacity="0.8"/>`;
}

const svg = `
<svg xmlns="http://www.w3.org/2000/svg" width="${WIDTH}" height="${HEIGHT}">
  <defs>
    <linearGradient id="sky" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="0" y2="400">
      <stop offset="0" stop-color="#D3ECFE"/>
      <stop offset="0.5" stop-color="#EEF8FF"/>
      <stop offset="1" stop-color="#FFFFFF"/>
    </linearGradient>
    <filter id="shadow" x="-50%" y="-50%" width="200%" height="220%">
      <feDropShadow dx="0" dy="2.5" stdDeviation="2.5" flood-color="#0A1E5C" flood-opacity="0.28"/>
    </filter>
  </defs>
  <rect width="${WIDTH}" height="${HEIGHT}" fill="url(#sky)"/>
  ${CHARMS.map(charm).join('')}
  <path d="M286 ${ICON_Y}H352M335 ${ICON_Y - 16}L352 ${ICON_Y}L335 ${ICON_Y + 16}" fill="none"
    stroke="#0B37C6" stroke-width="5" stroke-linecap="round" stroke-linejoin="round"/>
</svg>`;

for (const [scale, file] of [[1, 'background.png'], [2, 'background@2x.png']]) {
  const png = new Resvg(svg, { fitTo: { mode: 'zoom', value: scale } }).render().asPng();
  await writeFile(new URL(file, import.meta.url), png);
}
