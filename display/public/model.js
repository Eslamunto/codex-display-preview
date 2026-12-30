// No identifying information, drafts or access tokens go into browser history.
export const samples = [
  {title:'Pack for Sunday', detail:'Three trail essentials', icon:'pack', pages:[
    'Bring a water bottle, a trail map and a rain jacket.',
    'Fill your bottle before leaving. Keep the map and jacket near the top of your bag.'
  ]},
  {title:'Demo project', detail:'Find the project marker', icon:'folder', pages:[
    'The project marker is Aurora 42.',
    'Look in Welcome.md. You can also ask Codex to check the file on your Mac.'
  ]}
];

export const prompts = [
  'What is the marker in Welcome.md?',
  'List the files in the Demo project.',
];

const graphemes = new Intl.Segmenter(undefined, {granularity:'grapheme'});

// Bound lines for large glyphs and unbroken identifiers as well as English prose.
export function paginate(text) {
  const parts = [];
  let part = '', weight = 0;
  for (const word of text.trim().replace(/\s+/gu,' ').split(' ')) {
    const chars = Array.from(graphemes.segment(word), ({segment}) => segment);
    const size = ch => /^[ -~]$/.test(ch) ? 1 : 2;
    const total = chars.reduce((n,c) => n + size(c), 0);
    if (part && weight + total + 1 > 108) { parts.push(part); part = ''; weight = 0; }
    if (part) { part += ' '; weight++; }
    for (const ch of chars) {
      if (weight + size(ch) > 108) { parts.push(part); part = ''; weight = 0; }
      part += ch;
      weight += size(ch);
    }
  }
  if (part) parts.push(part);
  return parts;
}

export function nextFocus(rows, active, key) {
  const up = key === 'ArrowUp', down = key === 'ArrowDown';
  const y = rows.findIndex(row => row.includes(active));
  if (y < 0) return rows.flat()[0];
  const x = rows[y].indexOf(active);
  if (up || down) {
    const target = rows[y + (up ? -1 : 1)];
    return target?.[Math.min(x,target.length-1)] ?? active;
  }
  return rows[y][x + (key === 'ArrowLeft' ? -1 : 1)] ?? active;
}
