/**
 * Semantic color palette swapped by theme (dark / light / follow-system).
 * Accents, gradients and status colors stay constant across themes.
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
  return p;
}

/**
 * 主题着色：在深/浅底色的基础上换一套「氛围色」（背景/面板/表面/分隔线），
 * 强调色保持品牌蓝青，避免把整界面配色拆成两套维护。
 * tint: 0 默认 · 1 深海 · 2 森林 · 3 暖沙 · 4 玫紫
 */
export function applyTint(p: Palette, tint: number, dark: boolean): Palette {
  if (tint === 0) {
    return p;
  }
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
  if (tint === 1) {
    out.bg = dark ? '#05101F' : '#E2EBF6';
    out.panel = dark ? '#081A2E' : 'rgba(246,249,254,0.92)';
    out.card = dark ? 'rgba(88,166,255,0.07)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(88,166,255,0.10)' : 'rgba(30,90,160,0.06)';
  } else if (tint === 2) {
    out.bg = dark ? '#06140F' : '#E3F0E7';
    out.panel = dark ? '#0A1C15' : 'rgba(246,250,247,0.92)';
    out.card = dark ? 'rgba(52,211,153,0.07)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(52,211,153,0.10)' : 'rgba(20,120,80,0.06)';
  } else if (tint === 3) {
    out.bg = dark ? '#17110A' : '#F6EDDF';
    out.panel = dark ? '#1F1810' : 'rgba(254,250,244,0.92)';
    out.card = dark ? 'rgba(240,180,90,0.08)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(240,180,90,0.10)' : 'rgba(150,100,20,0.06)';
  } else if (tint === 4) {
    out.bg = dark ? '#140A16' : '#F4E8F2';
    out.panel = dark ? '#1D0F1F' : 'rgba(254,249,252,0.92)';
    out.card = dark ? 'rgba(217,120,220,0.08)' : 'rgba(255,255,255,0.82)';
    out.chip = dark ? 'rgba(217,120,220,0.10)' : 'rgba(120,20,110,0.06)';
  }
  return out;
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
  return p;
}
