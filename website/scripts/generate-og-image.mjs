import { Resvg } from '@resvg/resvg-js';
import { readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import satori from 'satori';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const rootDir = path.resolve(__dirname, '..', '..');
const websiteDir = path.join(rootDir, 'website');
const fontDir = path.join(rootDir, 'node_modules', '@expo-google-fonts', 'plus-jakarta-sans');
const fontPaths = [
  { weight: 400, path: path.join(fontDir, '400Regular', 'PlusJakartaSans_400Regular.ttf') },
  { weight: 500, path: path.join(fontDir, '500Medium', 'PlusJakartaSans_500Medium.ttf') },
  { weight: 600, path: path.join(fontDir, '600SemiBold', 'PlusJakartaSans_600SemiBold.ttf') },
  { weight: 700, path: path.join(fontDir, '700Bold', 'PlusJakartaSans_700Bold.ttf') },
  { weight: 800, path: path.join(fontDir, '800ExtraBold', 'PlusJakartaSans_800ExtraBold.ttf') },
];

const WIDTH = 1200;
const HEIGHT = 630;
const fontFamily = 'Plus Jakarta Sans';

function h(type, props, ...children) {
  const flatChildren = children.flat().filter((child) => child !== null && child !== undefined && child !== false);
  const nextProps = props || {};
  const hasElementChild = flatChildren.some((child) => typeof child === 'object');
  const style =
    type === 'div' && hasElementChild && !nextProps.style?.display
      ? { ...(nextProps.style || {}), display: 'flex' }
      : nextProps.style;

  return {
    type,
    props: {
      ...nextProps,
      style,
      children: flatChildren.length <= 1 ? flatChildren[0] : flatChildren,
    },
  };
}

function iconMark(size) {
  const scale = size / 42;
  const circle = (diameter, color, extra = {}) =>
    h('div', {
      style: {
        position: 'absolute',
        left: (size - diameter * scale) / 2,
        top: (size - diameter * scale) / 2,
        width: diameter * scale,
        height: diameter * scale,
        borderRadius: diameter * scale,
        backgroundColor: color,
        ...extra,
      },
    });

  return h(
    'div',
    {
      style: {
        position: 'relative',
        width: size,
        height: size,
        borderRadius: 10 * scale,
        backgroundColor: '#7DD3FC',
        display: 'flex',
        flexShrink: 0,
      },
    },
    circle(28, '#0B37C6'),
    circle(20, '#F8FAFC'),
    circle(13.2, '#38BDF8'),
    circle(6.8, '#0F172A'),
    h('div', {
      style: {
        position: 'absolute',
        left: 14.6 * scale,
        top: 10.1 * scale,
        width: 3.4 * scale,
        height: 3.4 * scale,
        borderRadius: 99,
        backgroundColor: 'rgba(255,255,255,0.72)',
      },
    })
  );
}

// The panel is the README screenshot: a real render of DashboardView from CI.
// Regenerate this image whenever docs/assets/screenshot.png changes.
const PANEL_PATH = path.join(rootDir, 'docs', 'assets', 'screenshot.png');
const PANEL_WIDTH = 420;
const PANEL_HEIGHT = 520;

function productShot(panelSrc) {
  return h(
    'div',
    {
      style: {
        position: 'absolute',
        left: 704,
        top: 55,
        width: PANEL_WIDTH,
        height: PANEL_HEIGHT,
        borderRadius: 20,
        boxShadow: '0 24px 60px rgba(15, 23, 42, 0.18)',
        display: 'flex',
      },
    },
    h('img', { src: panelSrc, width: PANEL_WIDTH, height: PANEL_HEIGHT, style: { width: PANEL_WIDTH, height: PANEL_HEIGHT } })
  );
}

function card(panelSrc) {
  return h(
    'div',
    {
      style: {
        width: WIDTH,
        height: HEIGHT,
        position: 'relative',
        backgroundColor: '#F4FBFF',
        fontFamily,
        overflow: 'hidden',
        display: 'flex',
      },
    },
    h(
      'div',
      {
        style: {
          position: 'absolute',
          left: 72,
          top: 66,
          display: 'flex',
          alignItems: 'center',
          gap: 16,
        },
      },
      iconMark(42),
      h('div', { style: { fontSize: 40, lineHeight: '42px', fontWeight: 720, color: '#0F172A' } }, 'Nazar')
    ),
    h(
      'div',
      {
        style: {
          position: 'absolute',
          left: 72,
          top: 174,
          display: 'flex',
          flexDirection: 'column',
          gap: 2,
        },
      },
      h('div', { style: { fontSize: 74, lineHeight: 1.08, fontWeight: 800, color: '#0F172A' } }, 'Know when'),
      h('div', { style: { fontSize: 74, lineHeight: 1.08, fontWeight: 800, color: '#0F172A' } }, 'the services you'),
      h('div', { style: { fontSize: 74, lineHeight: 1.08, fontWeight: 800, color: '#0F172A' } }, 'rely on go down.')
    ),
    h(
      'div',
      {
        style: {
          position: 'absolute',
          left: 76,
          top: 430,
          maxWidth: 585,
          fontSize: 21,
          lineHeight: 1.35,
          fontWeight: 500,
          color: '#334155',
        },
      },
      'Nazar lives in your menu bar and notifies you about outages and service updates for GitHub, Slack, OpenAI, and 1,800+ more services.'
    ),
    h(
      'div',
      {
        style: {
          position: 'absolute',
          left: 76,
          top: 552,
          fontSize: 21,
          color: '#64748B',
          letterSpacing: 0,
        },
      },
      'usenazar.com'
    ),
    productShot(panelSrc)
  );
}

const fontData = await Promise.all(
  fontPaths.map(async (font) => ({
    name: fontFamily,
    data: await readFile(font.path),
    weight: font.weight,
    style: 'normal',
  }))
);
const panelSrc = `data:image/png;base64,${(await readFile(PANEL_PATH)).toString('base64')}`;
const svg = await satori(card(panelSrc), {
  width: WIDTH,
  height: HEIGHT,
  fonts: fontData,
});

await writeFile(path.join(websiteDir, 'og-image.svg'), svg);

const png = new Resvg(svg, {
  fitTo: {
    mode: 'width',
    value: WIDTH,
  },
}).render().asPng();

await writeFile(path.join(websiteDir, 'og-image.png'), png);
