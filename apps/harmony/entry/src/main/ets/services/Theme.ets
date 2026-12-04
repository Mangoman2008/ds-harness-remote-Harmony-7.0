/**
 * 语义色板：深/浅两套底色，再叠加「配色」预设（强调色 + 背景/面板/表面微调）。
 * 语义色（危险/成功/警告/信息）不随配色变化，避免同一状态在不同配色下含义漂移。
 */
export class Palette {
  /** Window / screen background. */
  bg: string = '';
  /** Overlay panel background (sessions drawer). */
  panel: string = '';
  /** Scrim behind overlays. */
  backdrop: string = '';
  /** Card / row / bubble surfaces. */
  card: string = '';
  /** Ghost chips and quiet buttons. */
  chip: string = '';
  /** Text input background. */
  inputBg: string = '';
  /** Hairline dividers and regular borders. */
  border: string = '';
  /** Emphasized borders. */
  borderStrong: string = '';
  /** Primary text. */
  text: string = '';
  /** Secondary text. */
  text2: string = '';
  /** Tertiary / hint text. */
  text3: string = '';
  /** 语义色：危险（停止 / 拒绝 / 断线）。深浅色共用同一组，保证两边观感一致。 */
  danger: string = '';
  dangerSoft: string = '';
  /** 语义色：成功（已连接 / 允许 / 运行正常）。 */
  success: string = '';
  successSoft: string = '';
  /** 语义色：警告（待确认 / 超时 / 离线）。 */
  warning: string = '';
  warningSoft: string = '';
  /** 语义色：信息（运行中 / 提示 / 强调）。 */
  info: string = '';
  infoSoft: string = '';
  /** 主强调色（链接 / 选中态 / 发送键右侧），由「配色」预设决定。 */
  accent: string = '';
  /** 强调色渐变起点（发送键 / 用户气泡），比 accent 深一档。 */
  accent2: string = '';
  /** 强调色的低透明度版本（选中底色 / 软标签）。 */
  accentSoft: string = '';
}

export function darkPalette(): Palette {
  const p: Palette = new Palette();
  p.bg = '#070B16';
  p.panel = '#0B101E';
  p.backdrop = 'rgba(2,5,12,0.55)';
  p.card = 'rgba(255,255,255,0.045)';
  p.chip = 'rgba(255,255,255,0.06)';
  p.inputBg = 'rgba(255,255,255,0.07)';
  p.border = 'rgba(255,255,255,0.11)';
  p.borderStrong = 'rgba(255,255,255,0.16)';
  p.text = '#EAF0FB';
  p.text2 = '#9AA5B8';
  p.text3 = '#6B7280';
  p.danger = '#F85749';
  p.dangerSoft = 'rgba(248,87,73,0.14)';
  p.success = '#34D399';
  p.successSoft = 'rgba(52,211,153,0.14)';
  p.warning = '#F5A623';
  p.warningSoft = 'rgba(245,166,35,0.14)';
  p.info = '#22D3EE';
  p.infoSoft = 'rgba(34,211,238,0.14)';
  p.accent = '#22D3EE';
  p.accent2 = '#4D6BFE';
  p.accentSoft = 'rgba(34,211,238,0.14)';
  return p;
}

/**
 * 「配色」预设（对齐上游 0.6.9 的 10 种）：0 默认 + 9 套配色。
 * 每套只改「强调色 + 背景/面板/表面/描边」四个氛围色，
 * 语义色（危险/成功/警告/信息）保持不变，避免同一状态在不同配色下含义漂移。
 *   0 默认 · 1 深海 · 2 森林 · 3 暖沙 · 4 玫紫
 *   5 靛蓝 · 6 石墨 · 7 青瓷 · 8 琥珀 · 9 樱粉
 */
export const TINT_COUNT: number = 10;

function copyPalette(p: Palette): Palette {
  const out: Palette = new Palette();
  out.bg = p.bg;
  out.panel = p.panel;
  out.backdrop = p.backdrop;
  out.card = p.card;
  out.chip = p.chip;
  out.inputBg = p.inputBg;
  out.border = p.border;
  out.borderStrong = p.borderStrong;
  out.text = p.text;
  out.text2 = p.text2;
  out.text3 = p.text3;
  out.danger = p.danger;
  out.dangerSoft = p.dangerSoft;
  out.success = p.success;
  out.successSoft = p.successSoft;
  out.warning = p.warning;
  out.warningSoft = p.warningSoft;
  out.info = p.info;
  out.infoSoft = p.infoSoft;
  out.accent = p.accent;
  out.accent2 = p.accent2;
  out.accentSoft = p.accentSoft;
  return out;
}

export function applyTint(p: Palette, tint: number, dark: boolean): Palette {
  if (tint <= 0) {
    return p;
  }
  const out: Palette = copyPalette(p);
  // 每套配色只有一组强调色（深浅色下再微调一档，保证在浅底上看得清）
  if (tint === 1) {
    // 深海
    out.bg = dark ? '#05101F' : '#E2EBF6';
    out.panel = dark ? '#081A2E' : 'rgba(246,249,254,0.92)';
    out.card = dark ? 'rgba(88,166,255,0.07)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(88,166,255,0.10)' : 'rgba(30,90,160,0.06)';
    out.accent = '#58A6FF';
    out.accent2 = '#22D3EE';
    out.accentSoft = 'rgba(88,166,255,0.15)';
  } else if (tint === 2) {
    // 森林
    out.bg = dark ? '#06140F' : '#E3F0E7';
    out.panel = dark ? '#0A1C15' : 'rgba(246,250,247,0.92)';
    out.card = dark ? 'rgba(52,211,153,0.07)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(52,211,153,0.10)' : 'rgba(20,120,80,0.06)';
    out.accent = '#34D399';
    out.accent2 = '#10B981';
    out.accentSoft = 'rgba(52,211,153,0.15)';
  } else if (tint === 3) {
    // 暖沙
    out.bg = dark ? '#17110A' : '#F6EDDF';
    out.panel = dark ? '#1F1810' : 'rgba(254,250,244,0.92)';
    out.card = dark ? 'rgba(240,180,90,0.08)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(240,180,90,0.10)' : 'rgba(150,100,20,0.06)';
    out.accent = dark ? '#F0B45A' : '#B27901';
    out.accent2 = '#E8A33D';
    out.accentSoft = 'rgba(240,180,90,0.15)';
  } else if (tint === 4) {
    // 玫紫
    out.bg = dark ? '#140A16' : '#F4E8F2';
    out.panel = dark ? '#1D0F1F' : 'rgba(254,249,252,0.92)';
    out.card = dark ? 'rgba(217,120,220,0.08)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(217,120,220,0.10)' : 'rgba(120,20,110,0.06)';
    out.accent = '#D978DC';
    out.accent2 = '#B36BE0';
    out.accentSoft = 'rgba(217,120,220,0.15)';
  } else if (tint === 5) {
    // 靛蓝（上游 0.6.9 的默认预设）
    out.bg = dark ? '#0A0E1F' : '#E6EAFB';
    out.panel = dark ? '#101733' : 'rgba(248,250,255,0.92)';
    out.card = dark ? 'rgba(126,154,255,0.08)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(126,154,255,0.11)' : 'rgba(40,60,140,0.06)';
    out.accent = '#7E9AFF';
    out.accent2 = '#5B78FA';
    out.accentSoft = 'rgba(126,154,255,0.16)';
  } else if (tint === 6) {
    // 石墨
    out.bg = dark ? '#101114' : '#E9E9EA';
    out.panel = dark ? '#17181C' : 'rgba(250,250,251,0.92)';
    out.card = dark ? 'rgba(255,255,255,0.06)' : 'rgba(255,255,255,0.84)';
    out.chip = dark ? 'rgba(255,255,255,0.08)' : 'rgba(30,30,34,0.06)';
    out.accent = dark ? '#B9BEC6' : '#6B6F76';
    out.accent2 = '#82868E';
    out.accentSoft = 'rgba(185,190,198,0.16)';
  } else if (tint === 7) {
    // 青瓷
    out.bg = dark ? '#07130F' : '#E4F1EC';
    out.panel = dark ? '#0C1D18' : 'rgba(248,252,250,0.92)';
    out.card = dark ? 'rgba(110,198,180,0.08)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(110,198,180,0.11)' : 'rgba(20,100,85,0.06)';
    out.accent = '#6EC6B4';
    out.accent2 = '#3FA38F';
    out.accentSoft = 'rgba(110,198,180,0.16)';
  } else if (tint === 8) {
    // 琥珀
    out.bg = dark ? '#1B1305' : '#F7EFDC';
    out.panel = dark ? '#241A0A' : 'rgba(254,250,242,0.92)';
    out.card = dark ? 'rgba(224,162,58,0.08)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(224,162,58,0.11)' : 'rgba(150,100,20,0.06)';
    out.accent = dark ? '#E0A23A' : '#906102';
    out.accent2 = '#B27901';
    out.accentSoft = 'rgba(224,162,58,0.16)';
  } else if (tint === 9) {
    // 樱粉
    out.bg = dark ? '#180A10' : '#FBE9EF';
    out.panel = dark ? '#22101A' : 'rgba(254,248,250,0.92)';
    out.card = dark ? 'rgba(241,119,113,0.08)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(241,119,113,0.11)' : 'rgba(160,40,60,0.06)';
    out.accent = dark ? '#F17771' : '#C23B3B';
    out.accent2 = '#E2664B';
    out.accentSoft = 'rgba(241,119,113,0.16)';
  }
  return out;
}

/** 配色卡上的色块：直接取该预设的强调色（深色版，色块在两种主题下都够亮）。 */
export function tintAccent(tint: number): string {
  return applyTint(darkPalette(), tint, true).accent;
}

export function lightPalette(): Palette {
  const p: Palette = new Palette();
  // 浅色不做纯白：底压到冷灰蓝、卡片留一点透，画面才不会一片惨白。
  p.bg = '#E7EDF6';
  p.panel = 'rgba(248,250,254,0.92)';
  p.backdrop = 'rgba(15,23,42,0.35)';
  p.card = 'rgba(255,255,255,0.82)';
  p.chip = 'rgba(15,23,42,0.055)';
  p.inputBg = 'rgba(255,255,255,0.78)';
  p.border = 'rgba(15,23,42,0.16)';
  p.borderStrong = 'rgba(15,23,42,0.24)';
  p.text = '#1B2437';
  p.text2 = '#5B6478';
  p.text3 = '#98A1B3';
  p.danger = '#E23D2E';
  p.dangerSoft = 'rgba(226,61,46,0.12)';
  p.success = '#1FA97B';
  p.successSoft = 'rgba(31,169,123,0.12)';
  p.warning = '#D78908';
  p.warningSoft = 'rgba(215,137,8,0.12)';
  p.info = '#0E9DBF';
  p.infoSoft = 'rgba(14,157,191,0.12)';
  p.accent = '#0E9DBF';
  p.accent2 = '#4D6BFE';
  p.accentSoft = 'rgba(14,157,191,0.12)';
  return p;
}
