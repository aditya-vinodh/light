export const AVATAR_SHAPES = [
  {
    id: 'lantern',
    label: 'Lantern',
    path: 'M 16 3 C 23.6 3 27.6 8.2 27.6 16.4 C 27.6 24.4 24.2 29 16 29 C 7.8 29 4.4 24.4 4.4 16.4 C 4.4 8.2 8.4 3 16 3 Z',
    shine: 'M 9.6 10.6 C 10.8 7.5 13.6 5.9 16.6 6 C 14.3 7 12.1 9 11.1 11.7 C 10.7 12.6 9.2 11.7 9.6 10.6 Z',
    eyeY: 16.8,
    eyeSpread: 3.7,
  },
  {
    id: 'orb',
    label: 'Orb',
    path: 'M 16 3.2 C 23.1 3.2 28.8 8.9 28.8 16 C 28.8 23.1 23.1 28.8 16 28.8 C 8.9 28.8 3.2 23.1 3.2 16 C 3.2 8.9 8.9 3.2 16 3.2 Z',
    shine: 'M 8.6 11.2 C 9.8 7.8 12.9 6.1 16.2 6.2 C 13.6 7.4 11.4 9.5 10.3 12.2 C 9.8 13.1 8.2 12.2 8.6 11.2 Z',
    eyeY: 16.2,
    eyeSpread: 3.8,
  },
  {
    id: 'drop',
    label: 'Dewdrop',
    path: 'M 16 2.6 C 18.8 2.6 27.8 11.8 27.8 19 C 27.8 25.1 22.8 29.2 16 29.2 C 9.2 29.2 4.2 25.1 4.2 19 C 4.2 11.8 13.2 2.6 16 2.6 Z',
    shine: 'M 10.6 13.4 C 11.7 10.1 13.8 7.5 15.6 6.2 C 14.2 8.6 12.9 11.3 12.1 14.2 C 11.8 15.1 10.3 14.4 10.6 13.4 Z',
    eyeY: 19.4,
    eyeSpread: 3.5,
  },
  {
    id: 'pebble',
    label: 'Pebble',
    path: 'M 11.4 4.8 C 15.6 3.2 22.2 4.1 25.8 8.2 C 29.3 12.2 29.5 19.4 25.6 24.1 C 21.8 28.6 14 29.3 8.8 26.4 C 3.8 23.6 2.7 17.1 4.4 11.8 C 5.6 8.1 7.9 6.1 11.4 4.8 Z',
    shine: 'M 8.4 11.4 C 9.7 8.4 12.5 6.7 15.6 6.6 C 13.1 7.9 11.1 9.9 10.1 12.3 C 9.7 13.2 8 12.4 8.4 11.4 Z',
    eyeY: 16.4,
    eyeSpread: 3.7,
  },
  {
    id: 'cloud',
    label: 'Cloud',
    path: 'M 16 4.4 C 19.8 4.4 22.4 6.7 23.1 9.4 C 26.8 9.8 29.4 12.9 29.4 16.7 C 29.4 21 26.4 24.4 22.4 25.1 C 20.8 27.6 18.6 28.6 16 28.6 C 13.4 28.6 11.2 27.6 9.6 25.1 C 5.6 24.4 2.6 21 2.6 16.7 C 2.6 12.9 5.2 9.8 8.9 9.4 C 9.6 6.7 12.2 4.4 16 4.4 Z',
    shine: 'M 10.8 10.2 C 11.8 7.8 14 6.6 16.4 6.8 C 14.5 7.8 12.8 9.2 12 11.1 C 11.6 11.9 10.4 11.1 10.8 10.2 Z',
    eyeY: 17.2,
    eyeSpread: 3.8,
  },
  {
    id: 'bloom',
    label: 'Bloom',
    path: 'M 16 4.4 C 18.9 1.8 23.6 3.1 24.5 6.9 C 28.3 7.8 29.6 12.5 27 15.4 C 29.6 18.3 28.3 23 24.5 23.9 C 23.6 27.7 18.9 29 16 26.4 C 13.1 29 8.4 27.7 7.5 23.9 C 3.7 23 2.4 18.3 5 15.4 C 2.4 12.5 3.7 7.8 7.5 6.9 C 8.4 3.1 13.1 1.8 16 4.4 Z',
    shine: 'M 9.8 10.2 C 10.8 7.6 13.2 6.3 15.8 6.5 C 13.7 7.6 11.9 9.2 11.1 11.2 C 10.7 12 9.5 11.1 9.8 10.2 Z',
    eyeY: 16.0,
    eyeSpread: 3.4,
  },
  {
    id: 'bell',
    label: 'Wisp',
    path: 'M 16 3.2 C 23.4 3.2 27.8 8.5 27.8 16.4 L 27.8 24.4 C 27.8 26.9 25.4 28.6 23.1 27.6 C 21.8 27 20.5 27 19.3 27.7 C 17.3 28.9 14.7 28.9 12.7 27.7 C 11.5 27 10.2 27 8.9 27.6 C 6.6 28.6 4.2 26.9 4.2 24.4 L 4.2 16.4 C 4.2 8.5 8.6 3.2 16 3.2 Z',
    shine: 'M 9.4 11 C 10.6 7.8 13.4 6 16.5 6.1 C 14.1 7.2 11.9 9.2 10.9 12 C 10.5 12.9 9 12 9.4 11 Z',
    eyeY: 16.2,
    eyeSpread: 3.6,
  },
  {
    id: 'prism',
    label: 'Crystal',
    path: 'M 14.1 3.1 C 15.3 2.4 16.7 2.4 17.9 3.1 L 26.2 7.9 C 27.4 8.6 28.1 9.8 28.1 11.2 L 28.1 20.8 C 28.1 22.2 27.4 23.4 26.2 24.1 L 17.9 28.9 C 16.7 29.6 15.3 29.6 14.1 28.9 L 5.8 24.1 C 4.6 23.4 3.9 22.2 3.9 20.8 L 3.9 11.2 C 3.9 9.8 4.6 8.6 5.8 7.9 Z',
    shine: 'M 9 11.2 C 10.3 8.2 13 6.5 16 6.4 C 13.7 7.6 11.6 9.6 10.5 12.1 C 10.1 13 8.6 12.2 9 11.2 Z',
    eyeY: 16.2,
    eyeSpread: 3.5,
  },
];

export const AVATAR_COLORS = [
  {
    id: 'blue',
    label: 'Sapphire',
    swatch: '#3B82F6',
    core: '#DBEAFE',
    mid: '#3B82F6',
    deep: '#1D4ED8',
    caustic: '#93C5FD',
    eye: '#0B1633',
  },
  {
    id: 'mint',
    label: 'Sea Glass',
    swatch: '#10B981',
    core: '#D1FAE5',
    mid: '#10B981',
    deep: '#047857',
    caustic: '#6EE7B7',
    eye: '#06261C',
  },
  {
    id: 'coral',
    label: 'Coral',
    swatch: '#F43F5E',
    core: '#FFE4E6',
    mid: '#F43F5E',
    deep: '#BE123C',
    caustic: '#FDA4AF',
    eye: '#320812',
  },
  {
    id: 'amber',
    label: 'Honey',
    swatch: '#F59E0B',
    core: '#FEF3C7',
    mid: '#F59E0B',
    deep: '#B45309',
    caustic: '#FDE68A',
    eye: '#331A04',
  },
  {
    id: 'violet',
    label: 'Amethyst',
    swatch: '#8B5CF6',
    core: '#EDE9FE',
    mid: '#8B5CF6',
    deep: '#5B21B6',
    caustic: '#C4B5FD',
    eye: '#1B0C3D',
  },
  {
    id: 'cyan',
    label: 'Glacier',
    swatch: '#06B6D4',
    core: '#CFFAFE',
    mid: '#06B6D4',
    deep: '#0E7490',
    caustic: '#67E8F9',
    eye: '#052630',
  },
  {
    id: 'rose',
    label: 'Quartz',
    swatch: '#EC4899',
    core: '#FCE7F3',
    mid: '#EC4899',
    deep: '#9D174D',
    caustic: '#F9A8D4',
    eye: '#33081E',
  },
  {
    id: 'peach',
    label: 'Tangerine',
    swatch: '#FB923C',
    core: '#FFEDD5',
    mid: '#F97316',
    deep: '#C2410C',
    caustic: '#FDBA74',
    eye: '#361505',
  },
  {
    id: 'indigo',
    label: 'Twilight',
    swatch: '#6366F1',
    core: '#E0E7FF',
    mid: '#6366F1',
    deep: '#3730A3',
    caustic: '#A5B4FC',
    eye: '#11103B',
  },
  {
    id: 'pearl',
    label: 'Moonlight',
    swatch: '#CBD5E1',
    core: '#FFFFFF',
    mid: '#CBD5E1',
    deep: '#64748B',
    caustic: '#F1F5F9',
    eye: '#141B29',
  },
];

// Map any legacy single-part preset IDs cleanly into the new shape + color model
const LEGACY_PRESET_MAP = {
  gem: ['prism', 'mint'],
  blob: ['orb', 'blue'],
  prism: ['drop', 'coral'],
  clover: ['bloom', 'amber'],
  cloud: ['pebble', 'violet'],
  diamond: ['prism', 'cyan'],
  capsule: ['lantern', 'peach'],
  burst: ['bloom', 'rose'],
};

export function hashString(str = '') {
  let h = 2166136261;
  for (let i = 0; i < str.length; i += 1) {
    h ^= str.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return h >>> 0;
}

export function makePresetAvatar(shapeId, colorId) {
  return `preset:${shapeId}:${colorId}`;
}

export function resolveAvatar(avatar, seed = 'main') {
  if (typeof avatar === 'string' && avatar.startsWith('data:image/')) {
    return { kind: 'image', src: avatar };
  }

  if (typeof avatar === 'string' && avatar.startsWith('preset:')) {
    const rest = avatar.slice('preset:'.length);
    const parts = rest.split(':');
    if (parts.length === 2) {
      const shape = AVATAR_SHAPES.find((s) => s.id === parts[0]);
      const color = AVATAR_COLORS.find((c) => c.id === parts[1]);
      if (shape && color) return { kind: 'preset', shape, color };
    } else if (LEGACY_PRESET_MAP[rest]) {
      const [sId, cId] = LEGACY_PRESET_MAP[rest];
      const shape = AVATAR_SHAPES.find((s) => s.id === sId) || AVATAR_SHAPES[0];
      const color = AVATAR_COLORS.find((c) => c.id === cId) || AVATAR_COLORS[0];
      return { kind: 'preset', shape, color };
    }
  }

  const h = hashString(seed);
  const shape = AVATAR_SHAPES[h % AVATAR_SHAPES.length];
  const color = AVATAR_COLORS[(h >>> 4) % AVATAR_COLORS.length];
  return { kind: 'preset', shape, color };
}

/**
 * Center-crops and resizes any uploaded image file to a crisp 128x128 square Data URL
 * so custom avatars stay lightweight (< 20 KB) in SQLite.
 */
export function resizeAvatarFile(file) {
  return new Promise((resolve, reject) => {
    if (!file || !file.type.startsWith('image/')) {
      reject(new Error('Please choose an image file (PNG, JPG, WebP, or GIF).'));
      return;
    }

    const reader = new FileReader();
    reader.onerror = () => reject(new Error('Could not read image file.'));
    reader.onload = () => {
      const img = new Image();
      img.onerror = () => reject(new Error('Could not decode image file.'));
      img.onload = () => {
        const size = 128;
        const canvas = document.createElement('canvas');
        canvas.width = size;
        canvas.height = size;
        const ctx = canvas.getContext('2d');
        if (!ctx) {
          reject(new Error('Canvas unavailable.'));
          return;
        }

        const side = Math.min(img.width, img.height);
        const sx = (img.width - side) / 2;
        const sy = (img.height - side) / 2;
        ctx.imageSmoothingEnabled = true;
        ctx.imageSmoothingQuality = 'high';
        ctx.drawImage(img, sx, sy, side, side, 0, 0, size, size);

        let dataUrl = canvas.toDataURL('image/webp', 0.86);
        if (!dataUrl.startsWith('data:image/webp') || dataUrl.length > 60_000) {
          dataUrl = canvas.toDataURL('image/jpeg', 0.85);
        }
        if (dataUrl.length > 62_000) {
          dataUrl = canvas.toDataURL('image/jpeg', 0.7);
        }
        resolve(dataUrl);
      };
      img.src = String(reader.result);
    };
    reader.readAsDataURL(file);
  });
}
