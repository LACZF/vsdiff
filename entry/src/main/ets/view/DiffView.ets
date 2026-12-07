import { display } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { picker } from '@kit.CoreFileKit';
import { AppTheme } from '../common/Theme';
import { Format } from '../common/Format';
import { BinarySettings, FontSettings } from '../common/Settings';
import {
  BinaryByte,
  BinaryRow,
  DiffRow,
  DiffRowType,
  DiffSegment,
  FileDiff,
  LoadedText,
  UnifiedRow
} from '../model/DiffModels';
import { DiffRowsResult, TextDiffEngine } from '../core/TextDiff';
import { BinaryDiffEngine } from '../core/BinaryDiff';
import { FileService, delay } from '../core/FileService';
import { HistoryService } from '../core/HistoryService';
import { TextBufferPatchResult, TextPatchEngine } from '../core/TextPatch';
import { BinaryRowSource } from './BinaryRowSource';

/** 占位行的内容：零宽空格，渲染上不可见。读取编辑器文本时整行等于它的行会被剔除。 */
const PAD_MARKER: string = '\u200B';

function lineCells(line: string): number {
  let cells: number = 0;
  for (let j = 0; j < line.length; j++) {
    cells += line.charCodeAt(j) === 9 ? 4 : 1;
  }
  return cells;
}

class EditorLineStyle {
  type: DiffRowType = DiffRowType.Equal;
  segments: Array<DiffSegment> = [];
  /** 预留空位行：对侧新增/删除块在本侧补齐对齐用的空行。 */
  placeholder: boolean = false;
}

/** 一段连续的预留空位区域：斜线底纹覆盖的矩形。 */
class PlaceholderRun {
  top: number = 0;
  height: number = 0;
}

/** 一次程序化垂直滚动的记录：目标偏移 + 时间，用于识别滚动事件里的回声。 */
class ScrollEchoMark {
  y: number = 0;
  at: number = 0;
}

/** 编辑器填充时单个 span 允许的最大行数/字符数，防止合并出超长 span。 */
const EDITOR_SPAN_MAX_LINES: number = 512;
const EDITOR_SPAN_MAX_CHARS: number = 32768;

/**
 * 编辑器一侧的“补齐后行模型”。
 * 为了让左右编辑器逐行对齐，本侧缺失的行（对侧的新增块）用占位行补齐；
 * 所有编辑器相关的偏移、行号、高度都基于这个补齐后的行序列。
 * realAt[i] 为 0 表示第 i+1 行是占位行，否则是对应缓冲区的真实行号。
 */
class EditorPad {
  lines: Array<string> = [''];
  starts: Array<number> = [0];
  realAt: Array<number> = [1];
  indexByReal: Map<number, number> = new Map<number, number>();
  count: number = 1;
  totalLength: number = 0;
  maxCells: number = 0;
  text: string = '';
  version: number = 0;

  fill(lines: Array<string>, realAt: Array<number>,
    indexByReal: Map<number, number>): void {
    this.lines = lines;
    this.realAt = realAt;
    this.indexByReal = indexByReal;
    this.count = lines.length;
    this.text = lines.join('\n');
    this.starts = [];
    let offset: number = 0;
    let maxCells: number = 0;
    for (let i = 0; i < lines.length; i++) {
      this.starts.push(offset);
      offset += lines[i].length + 1;
      const cells: number = lineCells(lines[i]);
      if (cells > maxCells) {
        maxCells = cells;
      }
    }
    this.totalLength = Math.max(0, offset - 1);
    this.maxCells = maxCells;
  }
}

/** 中间合并栏里的一项 = 一个差异块的箭头组：gap 是组上方要留出的空白高度，组内 ←/→ 并排一行。 */
class MergeSlot {
  gap: number = 0;
  rowId: number = 0;
}

/**
 * 差异查看器：文本支持并排/统一视图、自动换行、仅显示差异；
 * 二进制支持并排/统一字节行、仅显示差异，以及上一处/下一处跳转。
 * 并排文本视图不再区分“查看/编辑”模式：左右两侧各是一份始终可编辑的 RichEditor，
 * 点击任意一侧即可直接输入，行号和逐行差异高亮保留；统一视图只用于查看和按块同步。
 * 编辑和同步都只修改内存缓冲区，只有点击“保存”或按 Ctrl+S 时才写回文件。
 */
@Component
export struct DiffView {
  @State session: FileDiff = new FileDiff();
  // 全屏由页面统一控制：隐藏应用页头（标签栏保留），系统状态栏保持原样。
  // 全屏时本视图只保留文件名与功能按钮，统计、提示等其余信息一律不显示。
  @Prop fullscreen: boolean = false;
  onBack: () => void = () => {};
  onSynced: () => void = () => {};
  onEditDirtyChange: (dirty: boolean) => void = () => {};
  onToggleFullscreen: () => void = () => {};

  @State viewMode: number = 0;
  @State wrapLines: boolean = true;
  @State onlyChanges: boolean = false;
  @State displayRows: Array<DiffRow> = [];
  @State unifiedRows: Array<UnifiedRow> = [];
  @State changeRowIndexes: Array<number> = [];
  @State currentChange: number = 0;
  @State displayTruncated: boolean = false;
  @State syncing: boolean = false;
  @State syncNotice: string = '';
  @State syncError: boolean = false;
  @State selectionStart: number = -1;
  @State selectionEnd: number = -1;
  @State allRowsSelected: boolean = false;
  @State mouseSelecting: boolean = false;
  @State leftBuffer: string = '';
  @State rightBuffer: string = '';
  // 行号栏、编辑器高度和内容宽度都在 build 里按行数与最大列宽计算，而 leftBufferLines /
  // rightBufferLines 是普通字段，读它们不会让节点重新渲染。这里额外保留 @State 副本，
  // 否则空白对比从 1 行开始编辑后，行号栏会一直停在第一行、编辑器也不会跟着变高。
  @State leftLineCount: number = 1;
  @State rightLineCount: number = 1;
  // 补齐占位行后的编辑器行模型：驱动行号栏、编辑器高度、内容宽度和滚动联动。
  @State leftPad: EditorPad = new EditorPad();
  @State rightPad: EditorPad = new EditorPad();
  @State leftDirty: boolean = false;
  @State rightDirty: boolean = false;
  @State focusedSide: number = 0;
  @State editorLine: number = 1;
  @State pendingFileCopy: number = 0;
  @StorageLink('diffFontSize') diffFontSize: number = FontSettings.DEFAULT_SIZE;
  @StorageLink('binaryGroupSize') binaryGroupSize: number = BinarySettings.DEFAULT_GROUP_SIZE;

  private scroller: ListScroller = new ListScroller();
  private leftEditorScroller: Scroller = new Scroller();
  private rightEditorScroller: Scroller = new Scroller();
  // 编辑器内容横向滚动：滑动条固定在面板底部，内容过长时可以拖动查看整行。
  private leftHEditorScroller: Scroller = new Scroller();
  private rightHEditorScroller: Scroller = new Scroller();
  @State leftHViewport: number = 0;
  @State rightHViewport: number = 0;
  @State leftHOffset: number = 0;
  @State rightHOffset: number = 0;
  private leftHDragBase: number = 0;
  private rightHDragBase: number = 0;
  // 两侧编辑器横向滚动联动：刚被程序化滚动的一侧，其滚动事件直接丢弃。
  private hScrollRelaySide: number = -1;
  // 预留空位的斜线底纹贴图：运行时生成 8x8 像素的小瓷砖，按 XY 平铺。
  @State hatchTile: image.PixelMap | undefined = undefined;
  // 两侧编辑器的实测渲染高度：RichEditor 不设固定高度、随内容自适应（见 faqs-arkui-667），
  // 通过 onAreaChange 读回真实高度；行号栏高度、底纹定位、滚动换算都以实测值为准。
  // 之前按估算/探针行高给 RichEditor 设固定高度，只要和真实渲染有零点几像素的累计误差，
  // 内容就会超出固定高度，RichEditor 随即开启内部滚动并抢占滑动手势，外层反而滑不动。
  @State leftEditorRenderHeight: number = 0;
  @State rightEditorRenderHeight: number = 0;
  // 中间合并栏的滚动容器：内容是按差异块排好的箭头，偏移跟随编辑器。
  private mergeScroller: Scroller = new Scroller();
  private displayLimit: number = 5000;
  private binarySource: BinaryRowSource = new BinaryRowSource();
  private viewportWidth: number = 360;
  private listWindowY: number = 0;
  // 只读差异列表的可视区宽度：关闭自动换行时用它保证列表至少铺满可视区。
  @State listViewportWidth: number = 0;
  private leftEditorViewportHeight: number = 420;
  private rightEditorViewportHeight: number = 420;
  // 程序化垂直滚动的近期目标记录（回声识别用）：只比对单一“最新目标”不可靠——
  // 快速拖动时发给对方的多个 scrollTo 会在飞行中被顶替，旧回声晚到时对不上最新值，
  // 会被误判成用户滑动，引发两侧互相回拉。这里保留近几百毫秒内的全部目标，命中任一即视为回声。
  private leftScrollMarks: Array<ScrollEchoMark> = [];
  private rightScrollMarks: Array<ScrollEchoMark> = [];
  // 每侧编辑器中当前选区覆盖的起止行（1 基），用于“所选行”合并。
  @State leftSelStartLine: number = 0;
  @State leftSelEndLine: number = 0;
  @State rightSelStartLine: number = 0;
  @State rightSelEndLine: number = 0;
  // 每侧编辑器当前是否有非空选区（光标停在某行不算），单行选区只合并那一行。
  @State leftSelActive: boolean = false;
  @State rightSelActive: boolean = false;
  private disposed: boolean = false;
  private changeStartSet: Set<number> = new Set<number>();
  private blockNumberByStart: Map<number, number> = new Map<number, number>();
  private selectionAnchor: number = -1;
  private mouseLastIndex: number = -1;
  private mouseDragged: boolean = false;
  private suppressClickUntil: number = 0;
  private leftLoaded: LoadedText = new LoadedText();
  private rightLoaded: LoadedText = new LoadedText();
  private leftBufferLines: Array<string> = [''];
  private rightBufferLines: Array<string> = [''];
  private leftLineNoCacheVersion: number = -1;
  private leftLineNoCacheText: string = '';
  private rightLineNoCacheVersion: number = -1;
  private rightLineNoCacheText: string = '';
  private padVersion: number = 0;
  // 只读差异列表在关闭自动换行时按最长行计算整体宽度，外面套一层横向滚动。
  private listMaxCells: number = 0;
  private leftSavedText: string = '';
  private rightSavedText: string = '';
  private buffersLoaded: boolean = false;
  private dirtyNotified: boolean = false;
  // 没有路径的一侧取消“另存为”时，saveAllDirty 需要直接收尾，不能当成保存成功去重新比较。
  private saveCanceled: boolean = false;
  private leftEditorController: RichEditorController = new RichEditorController();
  private rightEditorController: RichEditorController = new RichEditorController();
  private leftEditorReady: boolean = false;
  private rightEditorReady: boolean = false;
  private leftFillInFlight: boolean = false;
  private rightFillInFlight: boolean = false;
  private editorDiffTimer: number = -1;
  private editorFocusTimer: number = -1;
  private leftCaretOffset: number = 0;
  private rightCaretOffset: number = 0;
  private leftAppliedTypes: Array<number> = [];
  private rightAppliedTypes: Array<number> = [];
  private leftStylesFullRefresh: boolean = false;
  private rightStylesFullRefresh: boolean = false;

  private changeFontSize(delta: number): void {
    const next: number = FontSettings.clamp(this.diffFontSize + delta);
    if (next === this.diffFontSize) {
      return;
    }
    this.diffFontSize = next;
    if (this.isEditLayout()) {
      // 已写入的 span 不会跟随状态自动变字号，需要整份重新应用一次样式。
      this.setStylesFullRefresh(0, true);
      this.setStylesFullRefresh(1, true);
      this.applyEditorStyles(0);
      this.applyEditorStyles(1);
    }
  }

  private gutterFontSize(): number {
    return Math.max(8, this.diffFontSize - 2);
  }

  private lineHeightPx(): number {
    // 行高按字号的 1.25 倍计算，尽量压缩行间空白。
    return Math.max(this.diffFontSize + 1, Math.round(this.diffFontSize * 1.25));
  }

  private editorRenderHeightForSide(side: number): number {
    return side === 0 ? this.leftEditorRenderHeight : this.rightEditorRenderHeight;
  }

  private setEditorRenderHeight(side: number, height: number): void {
    if (side === 0) {
      this.leftEditorRenderHeight = height;
    } else {
      this.rightEditorRenderHeight = height;
    }
  }

  /** 编辑器行距：由实测渲染高度反推（(高度-顶部内边距)/行数），未测得时退回估算值。 */
  private editorAdvance(side: number): number {
    const height: number = this.editorRenderHeightForSide(side);
    const count: number = this.padForSide(side).count;
    if (height > 0 && count > 0) {
      return (height - this.editorTextTopInset()) / count;
    }
    return this.lineHeightPx();
  }

  /** 编辑器文本相对组件顶部的内边距，预留空位底纹的定位必须加上同样的偏移。 */
  private editorTextTopInset(): number {
    return 4;
  }

  private gutterWidth(): number {
    return Math.max(42, Math.round(this.diffFontSize * 2.6) + 10);
  }

  private unifiedGutterWidth(): number {
    return Math.max(36, Math.round(this.diffFontSize * 2.2) + 8);
  }

  private sideSignWidth(): number {
    return Math.max(14, Math.round(this.diffFontSize * 1.25));
  }

  private syncArrowWidth(): number {
    return Math.max(16, Math.round(this.diffFontSize * 1.4));
  }

  private syncGutterWidth(): number {
    return this.syncArrowWidth() * 2 + 8;
  }

  private unifiedSignWidth(): number {
    return Math.max(18, Math.round(this.diffFontSize * 1.5));
  }

  private separatorHeight(): number {
    return Math.max(18, this.lineHeightPx() + 4);
  }

  private separatorFontSize(): number {
    return Math.max(9, this.diffFontSize - 1);
  }

  private binaryFontSize(): number {
    return Math.max(9, Math.min(this.diffFontSize, 13));
  }

  private binaryOffsetWidth(): number {
    return Math.max(68, Math.round(this.binaryFontSize() * 6.0) + 12);
  }

  private binaryBytesPerRow(): number {
    return BinarySettings.bytesPerRow(this.binaryGroupSize);
  }

  private binaryCharWidth(): number {
    return Math.max(5, this.binaryFontSize() * 0.62);
  }

  private binaryContentWidth(): number {
    const bytes: number = this.binaryBytesPerRow();
    const groupGaps: number = Math.max(0, BinarySettings.GROUPS_PER_ROW - 1);
    const hexWidth: number = bytes * 3 * this.binaryCharWidth() +
      groupGaps * this.binaryCharWidth() + 14;
    const sideWidth: number = this.binaryOffsetWidth() + hexWidth * 2 + 28;
    const unifiedWidth: number = this.binaryOffsetWidth() + this.unifiedSignWidth() +
      hexWidth + bytes * this.binaryCharWidth() + 32;
    return Math.max(this.viewportWidth, sideWidth, unifiedWidth);
  }

  private isGroupBoundary(index: number, total: number): boolean {
    return (index + 1) % this.binaryGroupSize === 0 && index + 1 < total;
  }

  private changeGroupSize(size: number): void {
    const next: number = BinarySettings.normalize(size);
    if (next !== this.binaryGroupSize) {
      this.binaryGroupSize = next;
      this.rebuild();
    }
  }

  private canSyncFile(): boolean {
    return this.session.leftRef.length > 0 && this.session.rightRef.length > 0 &&
      !this.session.isIdentical;
  }

  private canCopyWholeFile(): boolean {
    if (this.canSyncFile()) {
      return true;
    }
    // 空白对比没有用户路径，整文件覆盖也只是在内存里换内容。
    return this.isScratchSide(0) && this.isScratchSide(1) && !this.session.isIdentical &&
      this.canEditSide(0) && this.canEditSide(1);
  }

  private canPatchText(): boolean {
    if (this.session.isBinary || this.session.textTruncated || this.session.isIdentical ||
      this.session.rows.length === 0) {
      return false;
    }
    if (this.session.leftRef.length > 0 && this.session.rightRef.length > 0 &&
      !this.session.leftMissing && !this.session.rightMissing) {
      return true;
    }
    // 没有用户路径的一侧（新建空文件对比、历史文本记录）仍在内存里，按块合并同样可用。
    return this.canEditSide(0) && this.canEditSide(1);
  }

  private canEditSide(side: number): boolean {
    if (this.session.isBinary || this.session.textTruncated || !this.buffersLoaded) {
      return false;
    }
    const loaded: LoadedText = this.loadedForSide(side);
    if (loaded.error.length > 0 || loaded.isBinary || loaded.truncated) {
      return false;
    }
    // 没有用户路径的一侧（新建空文件对比、历史文本记录）同样可以直接编辑。
    if (this.isScratchSide(side)) {
      return true;
    }
    if (side === 0) {
      return this.session.leftRef.length > 0 && !this.session.leftMissing;
    }
    return this.session.rightRef.length > 0 && !this.session.rightMissing;
  }

  private canEditAnySide(): boolean {
    return this.canEditSide(0) || this.canEditSide(1);
  }

  private sideLabel(side: number): string {
    return side === 0 ? '左侧' : '右侧';
  }

  private loadedForSide(side: number): LoadedText {
    return side === 0 ? this.leftLoaded : this.rightLoaded;
  }

  private bufferForSide(side: number): string {
    return side === 0 ? this.leftBuffer : this.rightBuffer;
  }

  private splitBufferLines(text: string): Array<string> {
    return text.length === 0 ? [''] : text.split('\n');
  }

  private setBufferForSide(side: number, text: string): void {
    const oldCount: number = side === 0 ? this.leftBufferLines.length : this.rightBufferLines.length;
    const lines: Array<string> = this.splitBufferLines(text);
    const lineCountChanged: boolean = oldCount !== lines.length;
    if (side === 0) {
      this.leftBufferLines = lines;
      this.leftLineCount = lines.length;
      this.leftBuffer = text;
      if (lineCountChanged) {
        this.leftStylesFullRefresh = true;
      }
    } else {
      this.rightBufferLines = lines;
      this.rightLineCount = lines.length;
      this.rightBuffer = text;
      if (lineCountChanged) {
        this.rightStylesFullRefresh = true;
      }
    }
  }

  private setStylesFullRefresh(side: number, refresh: boolean): void {
    if (side === 0) {
      this.leftStylesFullRefresh = refresh;
    } else {
      this.rightStylesFullRefresh = refresh;
    }
  }

  private stylesNeedFullRefresh(side: number): boolean {
    return side === 0 ? this.leftStylesFullRefresh : this.rightStylesFullRefresh;
  }

  private savedTextForSide(side: number): string {
    return side === 0 ? this.leftSavedText : this.rightSavedText;
  }

  private setSavedTextForSide(side: number, text: string): void {
    if (side === 0) {
      this.leftSavedText = text;
    } else {
      this.rightSavedText = text;
    }
  }

  private setDirtyForSide(side: number, dirty: boolean): void {
    if (side === 0) {
      this.leftDirty = dirty;
    } else {
      this.rightDirty = dirty;
    }
  }

  private bufferLines(side: number): Array<string> {
    return side === 0 ? this.leftBufferLines : this.rightBufferLines;
  }

  private bufferLineCount(side: number): number {
    // 读 @State 副本而不是 leftBufferLines.length，保证用到行数的节点能随编辑重新渲染。
    return Math.max(1, side === 0 ? this.leftLineCount : this.rightLineCount);
  }

  private ensureBuffersLoaded(): void {
    if (this.buffersLoaded) {
      return;
    }
    this.buffersLoaded = true;
    if (this.session.isBinary || this.session.textTruncated) {
      this.leftLoaded = new LoadedText();
      this.rightLoaded = new LoadedText();
      this.setBufferForSide(0, '');
      this.setBufferForSide(1, '');
      this.leftSavedText = '';
      this.rightSavedText = '';
      this.leftDirty = false;
      this.rightDirty = false;
      this.leftAppliedTypes = [];
      this.rightAppliedTypes = [];
      return;
    }
    this.leftLoaded = this.session.leftRef.length > 0 ?
      FileService.readText(this.session.leftRef) : new LoadedText();
    this.rightLoaded = this.session.rightRef.length > 0 ?
      FileService.readText(this.session.rightRef) : new LoadedText();
    this.setBufferForSide(0, FileService.normalizeLineEndings(this.leftLoaded.text));
    this.setBufferForSide(1, FileService.normalizeLineEndings(this.rightLoaded.text));
    this.leftSavedText = this.bufferForSide(0);
    this.rightSavedText = this.bufferForSide(1);
    this.leftDirty = false;
    this.rightDirty = false;
    this.leftAppliedTypes = [];
    this.rightAppliedTypes = [];
  }

  private reloadBuffersFromFiles(): void {
    this.buffersLoaded = false;
    this.ensureBuffersLoaded();
    this.leftEditorReady = false;
    this.rightEditorReady = false;
  }

  private hasUnsavedChanges(): boolean {
    return this.leftDirty || this.rightDirty || this.pendingFileCopy > 0;
  }

  private notifyDirtyState(): void {
    const dirty: boolean = this.hasUnsavedChanges();
    if (dirty === this.dirtyNotified) {
      return;
    }
    this.dirtyNotified = dirty;
    this.onEditDirtyChange(dirty);
  }

  private updateSideDirty(side: number): void {
    const dirty: boolean = this.bufferForSide(side) !== this.savedTextForSide(side);
    this.setDirtyForSide(side, dirty);
    this.notifyDirtyState();
  }

  /**
   * 并排文本视图本身就是编辑视图：只要至少一侧可编辑，就直接渲染两份可编辑内容，
   * 不需要先点击文字进入单独的编辑模式。
   */
  private isEditLayout(): boolean {
    return this.viewMode === 0 && !this.session.isBinary && !this.session.textTruncated &&
      this.canEditAnySide();
  }

  private controllerForSide(side: number): RichEditorController {
    return side === 0 ? this.leftEditorController : this.rightEditorController;
  }

  private editorReadyForSide(side: number): boolean {
    return side === 0 ? this.leftEditorReady : this.rightEditorReady;
  }

  private setEditorReadyForSide(side: number, ready: boolean): void {
    if (side === 0) {
      this.leftEditorReady = ready;
    } else {
      this.rightEditorReady = ready;
    }
  }

  private buildEditorLines(side: number): Array<EditorLineStyle> {
    const pad: EditorPad = this.padForSide(side);
    const lines: Array<EditorLineStyle> = [];
    for (let i = 0; i < pad.count; i++) {
      const style: EditorLineStyle = new EditorLineStyle();
      style.placeholder = pad.realAt[i] === 0;
      lines.push(style);
    }
    for (let i = 0; i < this.session.rows.length; i++) {
      const row: DiffRow = this.session.rows[i];
      if (row.type === DiffRowType.Separator) {
        continue;
      }
      const no: number = side === 0 ? row.leftNo : row.rightNo;
      if (no <= 0) {
        continue;
      }
      const idx: number | undefined = pad.indexByReal.get(no);
      if (idx === undefined || idx < 1 || idx > lines.length) {
        continue;
      }
      lines[idx - 1].type = row.type;
      lines[idx - 1].segments = side === 0 ? row.leftSegments : row.rightSegments;
      lines[idx - 1].placeholder = false;
    }
    return lines;
  }

  private padForSide(side: number): EditorPad {
    return side === 0 ? this.leftPad : this.rightPad;
  }

  private setPadForSide(side: number, pad: EditorPad): void {
    this.padVersion += 1;
    pad.version = this.padVersion;
    if (side === 0) {
      this.leftPad = pad;
    } else {
      this.rightPad = pad;
    }
  }

  private updatePadFromEditor(side: number, raw: string): void {
    this.setPadForSide(side, this.padFromRawText(raw));
  }

  /**
   * 按差异行构建一侧的补齐行模型：本侧存在的行照常显示，
   * 对侧独有的行（右侧新增块）在本侧插入一个占位空行，
   * 使左右编辑器逐行对齐、滚动联动不错位。
   */
  private buildPadFromRows(side: number): EditorPad {
    const pad: EditorPad = new EditorPad();
    const realLines: Array<string> = this.bufferLines(side);
    const rows: Array<DiffRow> = this.session.rows;
    const lines: Array<string> = [];
    const realAt: Array<number> = [];
    const indexByReal: Map<number, number> = new Map<number, number>();
    let maxNo: number = 0;
    for (let i = 0; i < rows.length; i++) {
      const row: DiffRow = rows[i];
      if (row.type === DiffRowType.Separator) {
        continue;
      }
      const no: number = side === 0 ? row.leftNo : row.rightNo;
      if (no > 0) {
        if (no > maxNo) {
          maxNo = no;
        }
        lines.push(no <= realLines.length ? realLines[no - 1] : '');
        realAt.push(no);
        indexByReal.set(no, lines.length);
      } else {
        lines.push(PAD_MARKER);
        realAt.push(0);
      }
    }
    // 行号覆盖不到的行（文件末尾换行产生的空行等）也要保留在编辑器里，
    // 否则读取编辑器文本时会丢失它们，导致刚打开就显示“未保存”。
    while (maxNo < realLines.length) {
      maxNo += 1;
      lines.push(realLines[maxNo - 1]);
      realAt.push(maxNo);
      indexByReal.set(maxNo, lines.length);
    }
    if (lines.length === 0) {
      lines.push('');
      realAt.push(1);
      indexByReal.set(1, 1);
    }
    pad.fill(lines, realAt, indexByReal);
    return pad;
  }

  /** 从编辑器实际文本反推补齐行模型：整行等于占位符的行视为预留空位。 */
  private padFromRawText(raw: string): EditorPad {
    const pad: EditorPad = new EditorPad();
    const lines: Array<string> = this.splitBufferLines(raw);
    const realAt: Array<number> = [];
    const indexByReal: Map<number, number> = new Map<number, number>();
    let realNo: number = 0;
    for (let i = 0; i < lines.length; i++) {
      if (lines[i] === PAD_MARKER) {
        realAt.push(0);
      } else {
        realNo += 1;
        realAt.push(realNo);
        indexByReal.set(realNo, i + 1);
      }
    }
    pad.fill(lines, realAt, indexByReal);
    return pad;
  }

  /** 剔除编辑器文本里的占位行，还原真实缓冲区内容。 */
  private stripPadText(raw: string): string {
    const lines: Array<string> = this.splitBufferLines(raw);
    const kept: Array<string> = [];
    for (let i = 0; i < lines.length; i++) {
      if (lines[i] === PAD_MARKER) {
        continue;
      }
      let line: string = lines[i];
      while (line.length > 0 && line.startsWith(PAD_MARKER)) {
        line = line.substring(PAD_MARKER.length);
      }
      kept.push(line);
    }
    return kept.length === 0 ? '' : kept.join('\n');
  }

  /** 真实行号在补齐行序列中的位置（1 基），找不到返回 0。 */
  private padIndexOfRealLine(side: number, realNo: number): number {
    if (realNo <= 0) {
      return 0;
    }
    const pad: EditorPad = this.padForSide(side);
    const idx: number | undefined = pad.indexByReal.get(realNo);
    return idx === undefined ? 0 : idx;
  }

  /** 补齐行位置（1 基）对应的真实行号；占位行取紧邻其上的真实行。 */
  private realLineAtPaddedIndex(side: number, padIndex: number): number {
    const pad: EditorPad = this.padForSide(side);
    if (pad.count === 0) {
      return 1;
    }
    for (let i = Math.min(padIndex, pad.count); i >= 1; i--) {
      if (pad.realAt[i - 1] > 0) {
        return pad.realAt[i - 1];
      }
    }
    for (let i = 1; i <= pad.count; i++) {
      if (pad.realAt[i - 1] > 0) {
        return pad.realAt[i - 1];
      }
    }
    return 1;
  }

  private lineStartsForSide(side: number): Array<number> {
    return this.padForSide(side).starts;
  }

  private lineNoAtOffset(side: number, offset: number): number {
    const starts: Array<number> = this.lineStartsForSide(side);
    if (starts.length === 0) {
      return 1;
    }
    let low: number = 0;
    let high: number = starts.length - 1;
    let result: number = 0;
    while (low <= high) {
      const mid: number = Math.floor((low + high) / 2);
      if (starts[mid] <= offset) {
        result = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return result + 1;
  }

  private caretOffsetForSide(side: number): number {
    return side === 0 ? this.leftCaretOffset : this.rightCaretOffset;
  }

  private setCaretOffsetForSide(side: number, offset: number): void {
    if (side === 0) {
      this.leftCaretOffset = offset;
    } else {
      this.rightCaretOffset = offset;
    }
  }

  private fillInFlightForSide(side: number): boolean {
    return side === 0 ? this.leftFillInFlight : this.rightFillInFlight;
  }

  private setFillInFlightForSide(side: number, inFlight: boolean): void {
    if (side === 0) {
      this.leftFillInFlight = inFlight;
    } else {
      this.rightFillInFlight = inFlight;
    }
  }

  private editorGutterWidth(): number {
    return 36;
  }

  private editorPaneWidth(): number {
    return Math.max(160, (this.viewportWidth - 8 - this.editorGutterWidth()) / 2);
  }

  private editorContentHeight(side: number): number {
    // 实测渲染高度优先；还没测到时先用估算值撑住首帧布局。
    const height: number = this.editorRenderHeightForSide(side);
    if (height > 0) {
      return height;
    }
    return this.padForSide(side).count * this.lineHeightPx() + 36;
  }

  private editorLineNoWidth(side: number): number {
    const digits: number = Math.max(1, this.padForSide(side).count.toString().length);
    const charWidth: number = Math.max(4, this.gutterFontSize() * 0.62);
    return Math.max(this.gutterWidth(), Math.ceil(digits * charWidth) + 12);
  }

  private editorContentWidthForPane(side: number, paneWidth: number): number {
    const maxCells: number = this.padForSide(side).maxCells;
    const viewport: number = Math.max(120, paneWidth - this.editorLineNoWidth(side) - 8);
    const content: number = maxCells * this.diffFontSize + 56;
    return Math.max(viewport, Math.min(content, 50000));
  }

  private editorLineNumbers(side: number): string {
    const pad: EditorPad = this.padForSide(side);
    const cachedVersion: number = side === 0 ?
      this.leftLineNoCacheVersion : this.rightLineNoCacheVersion;
    if (cachedVersion === pad.version) {
      return side === 0 ? this.leftLineNoCacheText : this.rightLineNoCacheText;
    }
    let text: string = '';
    for (let i = 0; i < pad.count; i++) {
      const real: number = pad.realAt[i];
      text += real > 0 ? real.toString() : ' ';
      if (i < pad.count - 1) {
        text += '\n';
      }
    }
    if (side === 0) {
      this.leftLineNoCacheVersion = pad.version;
      this.leftLineNoCacheText = text;
    } else {
      this.rightLineNoCacheVersion = pad.version;
      this.rightLineNoCacheText = text;
    }
    return text;
  }

  private editorBackground(side: number, type: DiffRowType): string {
    return side === 0 ? this.rowLeftColor(type) : this.rowRightColor(type);
  }

  private editorTextStyle(side: number, type: DiffRowType, changed: boolean): RichEditorTextStyle {
    const background: string = this.editorBackground(side, type);
    const color: string = changed ?
      (side === 0 ? AppTheme.removedText : AppTheme.addedText) : AppTheme.text;
    return {
      fontColor: color,
      fontSize: this.diffFontSize,
      fontFamily: 'monospace',
      fontWeight: changed ? FontWeight.Bold : FontWeight.Normal,
      lineHeight: this.lineHeightPx(),
      textBackgroundStyle: {
        color: background,
        radius: 0
      }
    };
  }

  private initAppliedTypes(side: number): void {
    // 填充时已按行类型写入 span，随后由 applyEditorStyles 只更新发生变化的差异行。
    // 占位行用 -1 标记：样式上等同相同行，但和真实内容行区分开。
    const lines: Array<EditorLineStyle> = this.buildEditorLines(side);
    const types: Array<number> = [];
    for (let i = 0; i < lines.length; i++) {
      types.push(lines[i].placeholder ? -1 : DiffRowType.Equal);
    }
    if (side === 0) {
      this.leftAppliedTypes = types;
    } else {
      this.rightAppliedTypes = types;
    }
  }

  private fillEditor(side: number): void {
    if (this.fillInFlightForSide(side) || this.disposed ||
      !this.isEditLayout() || !this.canEditSide(side)) {
      return;
    }
    this.setFillInFlightForSide(side, true);
    const controller: RichEditorController = this.controllerForSide(side);
    // 先按差异行补齐占位空位，行号栏、内容宽度、样式都以补齐后的行模型为准。
    const pad: EditorPad = this.buildPadFromRows(side);
    this.setPadForSide(side, pad);
    try {
      controller.deleteSpans();
      controller.setCaretOffset(0);
    } catch (e) {
      // 首次打开时没有内容可删除。
    }
    const styles: Array<EditorLineStyle> = this.buildEditorLines(side);
    try {
      // 连续同样式的行合并成一个 span 写入：大文件逐行 addTextSpan 是打开慢的
      // 主因之一（每行文本+换行各一次，几千行就是上万次跨组件调用），而相同行
      // 长跑道占绝大多数，合并后 span 数从约 2×行数降到样式段数。
      // 差异背景和词级加粗随后仍由 updateSpanStyle 按字符区间增量应用，
      // 与 span 划分无关；行尾换行跟随所在行的样式，语义与逐行写入一致。
      let i: number = 0;
      while (i < pad.count) {
        const type: DiffRowType = styles[i].type;
        let j: number = i;
        let chars: number = pad.lines[i].length;
        while (j + 1 < pad.count && styles[j + 1].type === type &&
          j - i + 1 < EDITOR_SPAN_MAX_LINES &&
          chars + pad.lines[j + 1].length + 1 <= EDITOR_SPAN_MAX_CHARS) {
          j += 1;
          chars += pad.lines[j].length + 1;
        }
        let text: string = pad.lines[i];
        for (let k: number = i + 1; k <= j; k++) {
          text += '\n' + pad.lines[k];
        }
        if (j < pad.count - 1) {
          text += '\n';
        }
        if (text.length > 0) {
          controller.addTextSpan(text, {
            style: this.editorTextStyle(side, type, false)
          });
        }
        i = j + 1;
      }
      this.setEditorReadyForSide(side, true);
      this.initAppliedTypes(side);
      this.setStylesFullRefresh(side, false);
      const caret: number = Math.min(this.caretOffsetForSide(side), pad.totalLength);
      controller.setCaretOffset(caret);
      if (side === this.focusedSide) {
        this.editorLine = this.realLineAtPaddedIndex(side, this.lineNoAtOffset(side, caret));
      }
      this.applyEditorStyles(side);
    } catch (e) {
      this.setEditorReadyForSide(side, false);
    } finally {
      this.setFillInFlightForSide(side, false);
    }
  }

  private scrollerForSide(side: number): Scroller {
    return side === 0 ? this.leftEditorScroller : this.rightEditorScroller;
  }

  private setEditorViewportHeight(side: number, height: number): void {
    if (side === 0) {
      this.leftEditorViewportHeight = height;
    } else {
      this.rightEditorViewportHeight = height;
    }
  }

  private viewportHeightForSide(side: number): number {
    return side === 0 ? this.leftEditorViewportHeight : this.rightEditorViewportHeight;
  }

  private hScrollerForSide(side: number): Scroller {
    return side === 0 ? this.leftHEditorScroller : this.rightHEditorScroller;
  }

  private hViewportForSide(side: number): number {
    return side === 0 ? this.leftHViewport : this.rightHViewport;
  }

  private setHViewportForSide(side: number, width: number): void {
    if (side === 0) {
      this.leftHViewport = width;
    } else {
      this.rightHViewport = width;
    }
  }

  private hOffsetForSide(side: number): number {
    return side === 0 ? this.leftHOffset : this.rightHOffset;
  }

  private setHOffsetForSide(side: number, offset: number): void {
    if (side === 0) {
      this.leftHOffset = offset;
    } else {
      this.rightHOffset = offset;
    }
  }

  private syncHOffset(side: number): void {
    let offset: number = 0;
    try {
      offset = this.hScrollerForSide(side).currentOffset().xOffset;
    } catch (e) {
      // 滚动器尚未绑定组件时忽略。
      return;
    }
    this.setHOffsetForSide(side, offset);
    this.syncOtherHScroll(side, offset);
  }

  /** 横向滚动联动：一侧滑动，另一侧跟到相同偏移（各自夹到自己的可滚动范围）。 */
  private syncOtherHScroll(side: number, offset: number): void {
    if (!this.isEditLayout() || this.disposed) {
      return;
    }
    const other: number = side === 0 ? 1 : 0;
    if (!this.canEditSide(other) || !this.editorReadyForSide(other)) {
      return;
    }
    // 这一侧刚被我们程序化滚动过，本次事件是自己造成的，直接丢弃。
    if (this.hScrollRelaySide === side) {
      this.hScrollRelaySide = -1;
      return;
    }
    let target: number = offset;
    const range: number = this.hScrollRange(other);
    if (target > range) {
      target = range;
    }
    if (target < 0) {
      target = 0;
    }
    // 目标偏移没变就不动对方，也不留“回声”标记，避免误吞用户下一次滚动。
    if (Math.abs(target - this.hOffsetForSide(other)) < 1) {
      return;
    }
    this.hScrollRelaySide = other;
    try {
      this.hScrollerForSide(other).scrollTo({ xOffset: target, yOffset: 0, animation: false });
    } catch (e) {
      this.hScrollRelaySide = -1;
      return;
    }
    this.setHOffsetForSide(other, target);
  }

  /** 生成 8x8 的斜线底纹贴图：透明底 + 一条 45° 斜线，配合 ImageRepeat.XY 平铺。 */
  private ensureHatchTile(): void {
    if (this.hatchTile !== undefined) {
      return;
    }
    const size: number = 8;
    const buffer: ArrayBuffer = new ArrayBuffer(size * size * 4);
    const pixels: Uint8Array = new Uint8Array(buffer);
    for (let y = 0; y < size; y++) {
      for (let x = 0; x < size; x++) {
        const index: number = (y * size + x) * 4;
        if ((x + y) % size === 0) {
          pixels[index] = 0x3C;
          pixels[index + 1] = 0x3C;
          pixels[index + 2] = 0x40;
          pixels[index + 3] = 0xFF;
        }
      }
    }
    const options: image.InitializationOptions = {
      size: { width: size, height: size },
      pixelFormat: image.PixelMapFormat.RGBA_8888,
      alphaType: image.AlphaType.PREMUL
    };
    image.createPixelMap(buffer, options).then((tile: image.PixelMap) => {
      if (this.disposed) {
        tile.release();
        return;
      }
      this.hatchTile = tile;
    }).catch(() => {
      // 贴图生成失败时预留空位退化为空白，不影响功能。
    });
  }

  /** 一侧编辑器里连续的预留空位区域，合并成一个个矩形，逐个铺斜线底纹。 */
  private placeholderRuns(side: number): Array<PlaceholderRun> {
    const runs: Array<PlaceholderRun> = [];
    const pad: EditorPad = this.padForSide(side);
    const lineHeight: number = this.editorAdvance(side);
    let start: number = -1;
    for (let i = 0; i < pad.count; i++) {
      const placeholder: boolean = pad.realAt[i] === 0;
      if (placeholder && start < 0) {
        start = i;
      }
      if (start >= 0 && (!placeholder || i === pad.count - 1)) {
        const end: number = placeholder ? pad.count : i;
        const run: PlaceholderRun = new PlaceholderRun();
        run.top = start * lineHeight + this.editorTextTopInset();
        run.height = (end - start) * lineHeight;
        if (run.height > 0) {
          runs.push(run);
        }
        start = -1;
      }
    }
    return runs;
  }

  /** 编辑器内容比可视区宽时才在面板底部显示可拖动的横向滑动条。 */
  private hThumbVisible(side: number): boolean {
    const viewport: number = this.hViewportForSide(side);
    if (viewport <= 0) {
      return false;
    }
    const content: number = this.editorContentWidthForPane(side, this.editorPaneWidth());
    return content > viewport + 1;
  }

  private hScrollRange(side: number): number {
    const range: number =
      this.editorContentWidthForPane(side, this.editorPaneWidth()) - this.hViewportForSide(side);
    return range > 0 ? range : 0;
  }

  private hThumbWidth(side: number): number {
    const viewport: number = this.hViewportForSide(side);
    const content: number = this.editorContentWidthForPane(side, this.editorPaneWidth());
    if (viewport <= 0 || content <= viewport) {
      return 0;
    }
    return Math.max(28, viewport * viewport / content);
  }

  private hThumbOffset(side: number): number {
    const range: number = this.hScrollRange(side);
    if (range <= 0) {
      return 0;
    }
    const viewport: number = this.hViewportForSide(side);
    const trackUsable: number = Math.max(1, viewport - 16 - this.hThumbWidth(side));
    const progress: number = Math.max(0, Math.min(1, this.hOffsetForSide(side) / range));
    return progress * trackUsable;
  }

  private beginHDrag(side: number): void {
    if (side === 0) {
      this.leftHDragBase = this.leftHOffset;
    } else {
      this.rightHDragBase = this.rightHOffset;
    }
  }

  private updateHDrag(side: number, dx: number): void {
    const range: number = this.hScrollRange(side);
    if (range <= 0) {
      return;
    }
    const viewport: number = this.hViewportForSide(side);
    const trackUsable: number = Math.max(1, viewport - 16 - this.hThumbWidth(side));
    const base: number = side === 0 ? this.leftHDragBase : this.rightHDragBase;
    let target: number = base + dx * range / trackUsable;
    if (target < 0) {
      target = 0;
    }
    if (target > range) {
      target = range;
    }
    try {
      this.hScrollerForSide(side).scrollTo({ xOffset: target, yOffset: 0, animation: false });
    } catch (e) {
      // 滚动器尚未绑定组件时忽略。
    }
    this.setHOffsetForSide(side, target);
  }

  /**
   * 本侧可以滚动的最大垂直偏移。较短的一侧到顶后不能再被同步拉动，
   * 目标偏移必须先夹到这个范围内，否则对方会一直把我们拽回去。
   */
  private maxScrollY(side: number): number {
    const maxY: number = this.editorContentHeight(side) - this.viewportHeightForSide(side);
    return maxY > 0 ? maxY : 0;
  }

  private scrollEditorToLine(side: number, lineNo: number): void {
    let y: number = Math.max(0,
      (lineNo - 1) * this.editorAdvance(side) - this.editorAdvance(side) * 2);
    const maxY: number = this.maxScrollY(side);
    if (y > maxY) {
      y = maxY;
    }
    this.markProgrammaticScroll(side, y);
    this.alignMergeScroller(y);
    try {
      this.scrollerForSide(side).scrollTo({ xOffset: 0, yOffset: y, animation: false });
    } catch (e) {
      // 滚动器尚未绑定组件时忽略；已留的记录到期自动作废，不会误吃后续事件。
    }
  }

  private scrollMarksForSide(side: number): Array<ScrollEchoMark> {
    return side === 0 ? this.leftScrollMarks : this.rightScrollMarks;
  }

  /** 记录一次程序化滚动目标，滚动事件命中近期任一目标（2px 内）即判定为我们自己触发的回声。 */
  private markProgrammaticScroll(side: number, y: number): void {
    const marks: Array<ScrollEchoMark> = this.scrollMarksForSide(side);
    const now: number = Date.now();
    const kept: Array<ScrollEchoMark> = [];
    for (let i = 0; i < marks.length; i++) {
      if (now - marks[i].at < 600) {
        kept.push(marks[i]);
      }
    }
    const mark: ScrollEchoMark = new ScrollEchoMark();
    mark.y = y;
    mark.at = now;
    kept.push(mark);
    while (kept.length > 16) {
      kept.shift();
    }
    if (side === 0) {
      this.leftScrollMarks = kept;
    } else {
      this.rightScrollMarks = kept;
    }
  }

  private isProgrammaticEcho(side: number, y: number): boolean {
    const marks: Array<ScrollEchoMark> = this.scrollMarksForSide(side);
    const now: number = Date.now();
    for (let i = marks.length - 1; i >= 0; i--) {
      if (now - marks[i].at >= 600) {
        break;
      }
      if (Math.abs(marks[i].y - y) < 2) {
        return true;
      }
    }
    return false;
  }

  /**
   * 两侧编辑器的垂直滚动联动。
   * 两侧编辑器按差异行补齐后逐行对齐、行距一致，直接同步偏移量就是精确对齐；
   * 不能按行号取整——取整会让两侧停在相差最多一行的位置（底纹对不上对侧内容），
   * 拖动“被取整”的一侧时前一段位移还会被当作回声忽略、之后另一侧再整行跳动。
   */
  private onEditorScroll(side: number): void {
    if (!this.isEditLayout() || this.syncing || this.disposed) {
      return;
    }
    let y: number = 0;
    try {
      y = this.scrollerForSide(side).currentOffset().yOffset;
    } catch (e) {
      return;
    }
    // 命中近期的任一程序化滚动目标（2px 内）即为我们自己触发的回声，忽略。
    // 保留全部近期目标而不是只比最新值：快速拖动时发给对方的多个 scrollTo 会在
    // 飞行中被顶替，旧回声晚到时对不上最新值，会被误判成用户滑动，
    // 引发两侧互相回拉，表现为偶发的不同步。
    if (this.isProgrammaticEcho(side, y)) {
      return;
    }
    this.alignMergeScroller(y);
    const other: number = side === 0 ? 1 : 0;
    if (!this.canEditSide(other)) {
      return;
    }
    // 目标偏移夹到对方可滚动范围内：较短的一侧到底后不再把较长的一侧拽回来。
    let targetY: number = y > 0 ? y : 0;
    const maxY: number = this.maxScrollY(other);
    if (targetY > maxY) {
      targetY = maxY;
    }
    // 对方已经在目标位置就不动它，跳过无意义的 scrollTo。
    let otherY: number = 0;
    try {
      otherY = this.scrollerForSide(other).currentOffset().yOffset;
    } catch (e) {
      return;
    }
    if (Math.abs(otherY - targetY) < 0.5) {
      return;
    }
    this.markProgrammaticScroll(other, targetY);
    try {
      this.scrollerForSide(other).scrollTo({ xOffset: 0, yOffset: targetY, animation: false });
    } catch (e) {
      // 滚动器尚未绑定组件时忽略；已留的记录到期自动作废。
    }
  }

  private ensureEditorCaretVisible(side: number, lineNo: number): void {
    try {
      const top: number = this.scrollerForSide(side).currentOffset().yOffset;
      const lineY: number = (lineNo - 1) * this.editorAdvance(side);
      if (lineY < top || lineY + this.editorAdvance(side) * 2 > top + this.viewportHeightForSide(side)) {
        this.scrollEditorToLine(side, lineNo);
        // 光标所在位置也要让另一侧可见，保持两边对照在同一条线上。
        const other: number = side === 0 ? 1 : 0;
        if (this.canEditSide(other)) {
          this.scrollEditorToLine(other, lineNo);
        }
      }
    } catch (e) {
      // 忽略滚动失败，不影响编辑。
    }
  }

  private onEditorReady(side: number): void {
    this.fillEditor(side);
  }

  /**
   * 缓冲区被整文件同步或保存后重新读取时，用新内容重填两侧编辑器。
   * 编辑器一直挂载的情况下不会再触发 onReady，必须显式重填。
   */
  private refillEditors(): void {
    if (!this.isEditLayout()) {
      return;
    }
    // 内容整份替换后，旧的滚动目标记录和选区行号都不再对应新内容。
    this.leftScrollMarks = [];
    this.rightScrollMarks = [];
    this.leftSelStartLine = 0;
    this.leftSelEndLine = 0;
    this.rightSelStartLine = 0;
    this.rightSelEndLine = 0;
    this.leftSelActive = false;
    this.rightSelActive = false;
    this.fillEditor(0);
    this.fillEditor(1);
    this.alignMergeScrollerFromEditors();
  }

  private readEditorText(side: number): string {
    const controller: RichEditorController = this.controllerForSide(side);
    let text: string = '';
    try {
      const spans = controller.getSpans();
      for (let i = 0; i < spans.length; i++) {
        const span: RichEditorTextSpanResult = spans[i] as RichEditorTextSpanResult;
        if (span.value.length > 0) {
          text += span.value;
        }
      }
    } catch (e) {
      return this.bufferForSide(side);
    }
    return FileService.normalizeLineEndings(text);
  }

  private syncEditorBuffer(side: number): void {
    if (!this.editorReadyForSide(side)) {
      return;
    }
    const raw: string = this.readEditorText(side);
    if (raw === this.padForSide(side).text) {
      return;
    }
    this.updatePadFromEditor(side, raw);
    const text: string = this.stripPadText(raw);
    if (text === this.bufferForSide(side)) {
      return;
    }
    this.setBufferForSide(side, text);
    this.updateSideDirty(side);
  }

  private onEditorChanged(side: number): void {
    if (this.syncing || this.disposed || this.fillInFlightForSide(side) ||
      !this.editorReadyForSide(side)) {
      return;
    }
    const raw: string = this.readEditorText(side);
    if (raw === this.padForSide(side).text) {
      return;
    }
    this.updatePadFromEditor(side, raw);
    const text: string = this.stripPadText(raw);
    if (text === this.bufferForSide(side)) {
      return;
    }
    this.setBufferForSide(side, text);
    this.updateSideDirty(side);
    this.scheduleEditorDiffRefresh();
  }

  private onEditorSelection(side: number, range: RichEditorRange): void {
    if (this.fillInFlightForSide(side)) {
      return;
    }
    let offset: number = 0;
    if (range.start !== undefined) {
      offset = range.start;
    }
    const endOffset: number = range.end !== undefined ? range.end : offset;
    const lowLine: number = this.lineNoAtOffset(side, Math.min(offset, endOffset));
    const highLine: number = this.lineNoAtOffset(side, Math.max(offset, endOffset));
    const lowReal: number = this.realLineAtPaddedIndex(side, lowLine);
    const highReal: number = this.realLineAtPaddedIndex(side, highLine);
    const hasSelection: boolean = offset !== endOffset;
    if (side === 0) {
      this.leftSelStartLine = lowReal;
      this.leftSelEndLine = highReal;
      this.leftSelActive = hasSelection;
    } else {
      this.rightSelStartLine = lowReal;
      this.rightSelEndLine = highReal;
      this.rightSelActive = hasSelection;
    }
    if (this.focusedSide !== side) {
      this.focusedSide = side;
    }
    this.setCaretOffsetForSide(side, offset);
    const lineNo: number = this.lineNoAtOffset(side, offset);
    const realLine: number = this.realLineAtPaddedIndex(side, lineNo);
    if (realLine !== this.editorLine) {
      this.editorLine = realLine;
    }
    // Ctrl+A 全选时不要为了露出光标把两侧滚回第一行，保持当前视图位置。
    const fullSelection: boolean = lowReal <= 1 && highReal >= this.bufferLineCount(side);
    if (!fullSelection) {
      this.ensureEditorCaretVisible(side, lineNo);
    }
  }

  /**
   * 编辑视图下 Ctrl+A：全选当前侧编辑器的全部文本，随后点中间箭头即可合并整文件。
   */
  private selectAllEditorText(): void {
    const side: number = this.editFocusSide();
    if (!this.editorReadyForSide(side)) {
      return;
    }
    const pad: EditorPad = this.padForSide(side);
    if (pad.totalLength === 0) {
      return;
    }
    if (side === 0) {
      this.leftSelStartLine = 1;
      this.leftSelEndLine = this.bufferLineCount(0);
      this.leftSelActive = true;
    } else {
      this.rightSelStartLine = 1;
      this.rightSelEndLine = this.bufferLineCount(1);
      this.rightSelActive = true;
    }
    try {
      this.controllerForSide(side).setSelection(0, pad.totalLength);
    } catch (e) {
      // 编辑器尚未就绪时忽略。
    }
  }

  private scheduleEditorDiffRefresh(): void {
    if (this.editorDiffTimer >= 0) {
      clearTimeout(this.editorDiffTimer);
    }
    this.editorDiffTimer = setTimeout(() => {
      this.editorDiffTimer = -1;
      if (this.disposed) {
        return;
      }
      this.refreshEditorDiff(true);
    }, 260);
  }

  private syncBothEditorBuffers(): void {
    if (this.syncing || this.disposed) {
      return;
    }
    this.syncEditorBuffer(0);
    this.syncEditorBuffer(1);
  }

  private clearEditorDiffTimer(): void {
    if (this.editorDiffTimer >= 0) {
      clearTimeout(this.editorDiffTimer);
      this.editorDiffTimer = -1;
    }
  }

  /** 重新比较前先把两侧编辑器的最新文本收进来，避免定时器间隙里的输入丢失。 */
  private syncLatestEditorText(): void {
    if (this.syncing || this.disposed) {
      return;
    }
    for (let side = 0; side <= 1; side++) {
      if (!this.editorReadyForSide(side) || this.fillInFlightForSide(side)) {
        continue;
      }
      const raw: string = this.readEditorText(side);
      if (raw === this.padForSide(side).text) {
        continue;
      }
      this.updatePadFromEditor(side, raw);
      const text: string = this.stripPadText(raw);
      if (text !== this.bufferForSide(side)) {
        this.setBufferForSide(side, text);
        this.updateSideDirty(side);
      }
    }
  }

  /** 比较后差异结构变了（占位空位挪了位置或数量变了）的侧要重填编辑器。 */
  private repairEditorPads(): void {
    for (let side = 0; side <= 1; side++) {
      if (!this.editorReadyForSide(side) || this.fillInFlightForSide(side) ||
        !this.canEditSide(side)) {
        continue;
      }
      const candidate: EditorPad = this.buildPadFromRows(side);
      if (candidate.text !== this.padForSide(side).text) {
        this.fillEditor(side);
      }
    }
  }

  /** 编辑器尚未就绪的侧按差异行先建补齐行模型，首屏行号栏和内容高度直接正确。 */
  private rebuildPadsFromRows(): void {
    for (let side = 0; side <= 1; side++) {
      if (this.canEditSide(side) && !this.editorReadyForSide(side) &&
        !this.fillInFlightForSide(side)) {
        this.setPadForSide(side, this.buildPadFromRows(side));
      }
    }
  }

  private refreshEditorDiff(applyStyles: boolean): void {
    this.syncLatestEditorText();
    const result: DiffRowsResult = TextDiffEngine.compare(this.leftBuffer, this.rightBuffer);
    const next: FileDiff = this.session.clone();
    next.rows = result.rows;
    next.stats = result.stats;
    next.leftDetail = this.bufferDetail(this.leftBuffer);
    next.rightDetail = this.bufferDetail(this.rightBuffer);
    this.session = next;
    // 行数据一变，差异块起点必须立刻重算。只在 applyStyles 分支里刷新样式而不重算块起点，
    // 中间栏就会继续按旧块位置画箭头——旧位置落进新的差异块里，看起来就是同一个块有多组箭头。
    this.changeRowIndexes = TextDiffEngine.changeIndexes(this.session.rows);
    this.updateChangeMarks();
    if (this.changeRowIndexes.length === 0) {
      this.currentChange = 0;
    } else if (this.currentChange < 1 || this.currentChange > this.changeRowIndexes.length) {
      this.currentChange = Math.min(Math.max(1, this.currentChange), this.changeRowIndexes.length);
    }
    if (applyStyles) {
      this.repairEditorPads();
      // 编辑会同时改变两侧的行类型（如修改行变成相同行），两侧样式都要刷新。
      this.applyEditorStyles(0);
      this.applyEditorStyles(1);
    } else {
      this.rebuild();
    }
    this.notifyDirtyState();
  }

  private bufferDetail(text: string): string {
    return `${TextDiffEngine.splitLines(text).length} 行 · ${text.length} 字符`;
  }

  private applyEditorStyles(side: number): void {
    if (side < 0 || !this.editorReadyForSide(side)) {
      return;
    }
    const controller: RichEditorController = this.controllerForSide(side);
    const lines: Array<EditorLineStyle> = this.buildEditorLines(side);
    const starts: Array<number> = this.lineStartsForSide(side);
    const texts: Array<string> = this.padForSide(side).lines;
    const fullRefresh: boolean = this.stylesNeedFullRefresh(side);
    const applied: Array<number> = side === 0 ? this.leftAppliedTypes : this.rightAppliedTypes;
    while (applied.length < lines.length) {
      applied.push(DiffRowType.Equal);
    }
    if (applied.length > lines.length) {
      applied.splice(lines.length, applied.length - lines.length);
    }
    for (let i = 0; i < lines.length; i++) {
      // 占位行样式等同相同行，但用 -1 与真实相同行区分，行性质变化时能被识别。
      const kind: number = lines[i].placeholder ? -1 : lines[i].type;
      const current: DiffRowType = lines[i].placeholder ? DiffRowType.Equal : lines[i].type;
      const previous: number = applied[i];
      if (!fullRefresh && kind === previous && current === DiffRowType.Equal) {
        continue;
      }
      const start: number = starts[i];
      const end: number = start + texts[i].length;
      if (end > start) {
        controller.updateSpanStyle({
          start: start,
          end: end,
          textStyle: this.editorTextStyle(side, current, false)
        });
        if (current !== DiffRowType.Equal && lines[i].segments.length > 0) {
          let offset: number = start;
          for (let j = 0; j < lines[i].segments.length; j++) {
            const segment: DiffSegment = lines[i].segments[j];
            if (segment.changed && segment.text.length > 0) {
              controller.updateSpanStyle({
                start: offset,
                end: offset + segment.text.length,
                textStyle: this.editorTextStyle(side, current, true)
              });
            }
            offset += segment.text.length;
          }
        }
      }
      if (i < lines.length - 1) {
        // 行尾换行符也跟随行类型着色/清除，避免空行和行尾残留旧背景。
        controller.updateSpanStyle({
          start: end,
          end: end + 1,
          textStyle: this.editorTextStyle(side, current, false)
        });
      }
      applied[i] = kind;
    }
    if (fullRefresh) {
      this.setStylesFullRefresh(side, false);
    }
  }

  private applyBufferPatch(rowId: number, toRight: boolean, block: boolean,
    endRowId: number = 0): void {
    if (this.syncing || !this.canPatchText()) {
      return;
    }
    this.ensureBuffersLoaded();
    const focusIndex: number = this.displayIndexForRowId(rowId);
    let result: TextBufferPatchResult = new TextBufferPatchResult();
    try {
      result = TextPatchEngine.applyToBuffers(this.leftBuffer, this.rightBuffer,
        this.session.rows, rowId, toRight, block, endRowId);
    } catch (e) {
      const error = e as Error;
      result.error = error.message.length > 0 ? error.message : '同步失败';
    }
    if (!result.success) {
      this.syncError = true;
      this.syncNotice = `同步失败：${result.error}`;
      return;
    }
    this.setBufferForSide(0, result.leftText);
    this.setBufferForSide(1, result.rightText);
    this.updateSideDirty(toRight ? 1 : 0);
    this.refreshAfterBufferChange(focusIndex, result.message);
  }

  private refreshAfterBufferChange(focusIndex: number, message: string): void {
    const result: DiffRowsResult = TextDiffEngine.compare(this.leftBuffer, this.rightBuffer);
    const next: FileDiff = this.session.clone();
    next.rows = result.rows;
    next.stats = result.stats;
    next.leftDetail = this.bufferDetail(this.leftBuffer);
    next.rightDetail = this.bufferDetail(this.rightBuffer);
    this.session = next;
    this.syncError = false;
    this.syncNotice = message;
    this.rebuild(focusIndex);
    // 整文件同步会直接替换一侧缓冲区，已挂载的编辑器需要按新内容重填。
    this.refillEditors();
    this.notifyDirtyState();
  }

  private applyWholeFileCopy(toRight: boolean): void {
    if (this.syncing || !this.canCopyWholeFile()) {
      return;
    }
    if (this.session.isBinary || this.session.textTruncated) {
      this.pendingFileCopy = toRight ? 1 : 2;
      this.syncError = false;
      this.syncNotice = toRight ?
        '已准备用左侧文件覆盖右侧，保存后才会写入文件。' :
        '已准备用右侧文件覆盖左侧，保存后才会写入文件。';
      this.notifyDirtyState();
      return;
    }
    this.ensureBuffersLoaded();
    if (toRight) {
      this.setBufferForSide(1, this.bufferForSide(0));
    } else {
      this.setBufferForSide(0, this.bufferForSide(1));
    }
    this.updateSideDirty(toRight ? 1 : 0);
    this.refreshAfterBufferChange(0, toRight ?
      '已用左侧内存内容覆盖右侧，保存后才会写回文件。' :
      '已用右侧内存内容覆盖左侧，保存后才会写回文件。');
  }

  private validateSideForSave(side: number): string {
    if (!this.canEditSide(side)) {
      return `${this.sideLabel(side)}文件不可编辑或无法读取。`;
    }
    const ref: string = side === 0 ? this.session.leftRef : this.session.rightRef;
    const actual: LoadedText = FileService.readText(ref);
    if (actual.error.length > 0) {
      return `${this.sideLabel(side)}读取失败：${actual.error}`;
    }
    if (actual.isBinary) {
      return `${this.sideLabel(side)}文件已变为二进制文件，无法保存文本。`;
    }
    if (actual.truncated) {
      return `${this.sideLabel(side)}文件超过 8 MB，无法保存文本编辑。`;
    }
    const actualText: string = FileService.normalizeLineEndings(actual.text);
    const loaded: LoadedText = this.loadedForSide(side);
    const actualHasNewline: boolean = actual.text.indexOf('\n') >= 0 || actual.text.indexOf('\r') >= 0;
    if (actualText !== this.savedTextForSide(side) ||
      actual.encoding !== loaded.encoding || actual.bom !== loaded.bom ||
      (actualHasNewline && actual.lineEnding !== loaded.lineEnding) ||
      actual.trailingNewline !== loaded.trailingNewline) {
      return `${this.sideLabel(side)}文件已被外部修改，请重新打开比较后再保存。`;
    }
    return '';
  }

  private isScratchSide(side: number): boolean {
    return side === 0 ? this.session.scratchLeft : this.session.scratchRight;
  }

  /**
   * 某一侧还没有用户路径（新建空文件对比、历史文本记录）且还有未保存修改，
   * 保存时需要先选路径。
   */
  private scratchUnsaved(): boolean {
    return (this.leftDirty && this.session.scratchLeft) ||
      (this.rightDirty && this.session.scratchRight);
  }

  private scratchFileName(side: number): string {
    const label: string = side === 0 ? this.session.leftLabel : this.session.rightLabel;
    const base: string = label.length > 0 ? label : '文本';
    return `${base.split('/').join('_').split('\\').join('_')}.txt`;
  }

  /**
   * 这一侧没有用户指定的位置：保存时先弹出保存选择器，写入成功后该侧
   * 就换成用户文件，后续保存直接写回，不再询问。取消选择不算保存失败。
   */
  private async saveScratchSide(side: number): Promise<string> {
    let target: string = '';
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [this.scratchFileName(side)];
      const uris: Array<string> = await new picker.DocumentViewPicker(context).save(options);
      if (uris.length === 0) {
        this.saveCanceled = true;
        return '';
      }
      target = uris[0];
    } catch (error) {
      const err = error as BusinessError;
      if (err.code === 13900042 || err.code === 16000003) {
        this.saveCanceled = true;
        return '';
      }
      return `${this.sideLabel(side)}保存位置选择失败：${err.message}`;
    }
    const loaded: LoadedText = this.loadedForSide(side);
    const text: string = FileService.toFileText(this.bufferForSide(side),
      loaded.lineEnding, loaded.trailingNewline);
    const writeError: string = FileService.writeText(target, text, 'utf-8', false);
    if (writeError.length > 0) {
      return `${this.sideLabel(side)}写入失败：${writeError}`;
    }
    if (side === 0) {
      this.session.leftRef = target;
      this.session.leftLabel = FileService.displayName(target);
      this.session.scratchLeft = false;
    } else {
      this.session.rightRef = target;
      this.session.rightLabel = FileService.displayName(target);
      this.session.scratchRight = false;
    }
    // 新文件按 UTF-8 无 BOM 写入；换行风格沿用刚才实际写入的文本。
    loaded.text = text;
    loaded.encoding = 'utf-8';
    loaded.bom = false;
    loaded.trailingNewline = text.length > 0 && (text.endsWith('\n') || text.endsWith('\r'));
    this.setSavedTextForSide(side, this.bufferForSide(side));
    this.setDirtyForSide(side, false);
    return '';
  }

  private async writeSide(side: number): Promise<string> {
    if (this.isScratchSide(side)) {
      return await this.saveScratchSide(side);
    }
    const validation: string = this.validateSideForSave(side);
    if (validation.length > 0) {
      return validation;
    }
    const ref: string = side === 0 ? this.session.leftRef : this.session.rightRef;
    const loaded: LoadedText = this.loadedForSide(side);
    const text: string = FileService.toFileText(this.bufferForSide(side),
      loaded.lineEnding, loaded.trailingNewline);
    const error: string = FileService.writeText(ref, text, loaded.encoding, loaded.bom);
    if (error.length > 0) {
      return `${this.sideLabel(side)}写入失败：${error}`;
    }
    // 写入成功后同步本次实际落盘的格式信息，避免另一侧保存失败后重试时误判外部修改。
    // 换行风格仍以 loaded.lineEnding 为准，避免内容暂时没有换行时丢失原文件的换行习惯。
    loaded.text = text;
    loaded.trailingNewline = text.length > 0 && (text.endsWith('\n') || text.endsWith('\r'));
    this.setSavedTextForSide(side, this.bufferForSide(side));
    this.setDirtyForSide(side, false);
    return '';
  }

  /**
   * 空白对比打开时两侧都没有路径，打开入口处无法写历史，只能等第一次保存
   * 写进用户文件后补一条。之后再次保存（包括补齐另一侧）用记录 id 覆盖旧记录，
   * 历史里始终只有一条指向最新文件的记录。
   */
  private recordBlankHistory(): void {
    if (!this.session.blankCompare) {
      return;
    }
    if (this.session.leftRef.length === 0 && this.session.rightRef.length === 0) {
      return;
    }
    if (this.session.historyId.length > 0) {
      HistoryService.delete(this.session.historyId);
    }
    this.session.historyId = HistoryService.addFile(this.session,
      this.session.leftRef, this.session.rightRef);
  }

  private async saveAllDirty(): Promise<void> {
    if (this.syncing) {
      return;
    }
    this.syncBothEditorBuffers();
    if (!this.hasUnsavedChanges()) {
      this.syncError = false;
      this.syncNotice = '没有未保存的修改。';
      return;
    }
    this.syncing = true;
    this.saveCanceled = false;
    AppStorage.setOrCreate('diffEditSaving', true);
    this.syncNotice = '';
    this.syncError = false;
    await delay(10);

    let error: string = '';
    const copyToRight: boolean = this.pendingFileCopy === 1;
    if (this.pendingFileCopy > 0) {
      const sourceRef: string = copyToRight ? this.session.leftRef : this.session.rightRef;
      const targetRef: string = copyToRight ? this.session.rightRef : this.session.leftRef;
      error = await FileService.copyFile(sourceRef, targetRef);
      if (error.length > 0) {
        error = `整文件保存失败：${error}`;
      } else {
        this.pendingFileCopy = 0;
      }
    }
    if (error.length === 0 && this.leftDirty) {
      error = await this.writeSide(0);
    }
    if (error.length === 0 && !this.saveCanceled && this.rightDirty) {
      error = await this.writeSide(1);
    }
    if (this.saveCanceled) {
      this.syncing = false;
      AppStorage.setOrCreate('diffEditSaving', false);
      this.syncError = false;
      this.syncNotice = '已取消保存。';
      return;
    }
    if (this.disposed) {
      AppStorage.setOrCreate('diffEditSaving', false);
      if (this.session.fromDirectory) {
        this.onSynced();
      }
      return;
    }
    if (error.length > 0) {
      this.syncing = false;
      AppStorage.setOrCreate('diffEditSaving', false);
      this.syncError = true;
      this.syncNotice = `保存失败：${error}`;
      this.notifyDirtyState();
      return;
    }

    const leftRef: string = this.session.leftRef;
    const rightRef: string = this.session.rightRef;
    const leftLabel: string = this.session.leftLabel;
    const rightLabel: string = this.session.rightLabel;
    const fromDirectory: boolean = this.session.fromDirectory;
    // 保存后可能只有一侧落到用户文件，另一侧仍没有路径，重新比较要保留这个状态。
    const scratchLeft: boolean = this.session.scratchLeft;
    const scratchRight: boolean = this.session.scratchRight;
    // 空白对比的标记和历史记录 id 也要跟着新会话走，否则下一次保存会再记一条。
    const blankCompare: boolean = this.session.blankCompare;
    const historyId: string = this.session.historyId;
    try {
      const next: FileDiff = FileService.diffFiles(leftRef, rightRef, leftLabel, rightLabel);
      next.fromDirectory = fromDirectory;
      next.scratchLeft = scratchLeft;
      next.scratchRight = scratchRight;
      next.blankCompare = blankCompare;
      next.historyId = historyId;
      // 空白对比里没有保存的一侧只是还没有文件，不该显示成“不存在”。
      if (scratchLeft && leftRef.length === 0) {
        next.leftMissing = false;
        next.leftDetail = '未保存';
        next.warning = FileService.stripMissingWarning(next.warning, 0);
      }
      if (scratchRight && rightRef.length === 0) {
        next.rightMissing = false;
        next.rightDetail = '未保存';
        next.warning = FileService.stripMissingWarning(next.warning, 1);
      }
      this.session = next;
      this.pendingFileCopy = 0;
      this.recordBlankHistory();
      this.reloadBuffersFromFiles();
      this.refillEditors();
      this.syncError = false;
      this.syncNotice = '已保存并重新比较。';
      this.rebuild(0);
      this.notifyDirtyState();
    } catch (e) {
      this.buffersLoaded = false;
      this.pendingFileCopy = 0;
      this.syncError = true;
      this.syncNotice = '文件已保存，但重新比较失败，请返回后重新打开。';
      this.notifyDirtyState();
    } finally {
      this.syncing = false;
      AppStorage.setOrCreate('diffEditSaving', false);
      if (fromDirectory) {
        this.onSynced();
      }
    }
  }

  private requestBackFromDiff(): void {
    if (this.syncing) {
      return;
    }
    // 返回前取回编辑器里的最后一次输入，让上层能正确判断是否存在未保存修改。
    this.syncBothEditorBuffers();
    this.clearEditorFocusTimer();
    this.onBack();
  }

  private setViewMode(mode: number): void {
    if (mode === this.viewMode) {
      return;
    }
    // 切换视图前先取回编辑器里尚未触发 onDidChange 的最后一次输入。
    this.syncBothEditorBuffers();
    this.clearEditorFocusTimer();
    this.leftEditorReady = false;
    this.rightEditorReady = false;
    this.viewMode = mode;
    this.rebuild();
  }

  private handleTextClick(index: number, event?: ClickEvent): void {
    // 只读差异列表里点击文字与点击行号等价：选择该行用于同步。
    this.handleRowClick(index, event);
  }

  private unifiedRowSide(row: UnifiedRow): number {
    if (row.type === DiffRowType.Removed) {
      return 0;
    }
    if (row.type === DiffRowType.Added) {
      return 1;
    }
    return row.rightNo > 0 ? 1 : 0;
  }

  /**
   * 切到并排视图并定位到指定侧的行首。统一视图和空文件占位都通过它进入编辑，
   * 不额外引入“编辑模式”。
   */
  private openEditorAt(side: number, lineNo: number): void {
    if (this.syncing || !this.canEditSide(side)) {
      return;
    }
    const line: number = Math.max(1, Math.min(lineNo, this.bufferLineCount(side)));
    // 编辑器里带有占位空位，滚动和定位都按补齐后的行位置换算。
    const padIndex: number = this.padIndexOfRealLine(side, line);
    const starts: Array<number> = this.lineStartsForSide(side);
    const offset: number = padIndex >= 1 && padIndex <= starts.length ?
      starts[padIndex - 1] : this.padForSide(side).totalLength;
    this.setCaretOffsetForSide(side, offset);
    this.focusedSide = side;
    this.editorLine = line;
    if (this.viewMode !== 0) {
      this.leftEditorReady = false;
      this.rightEditorReady = false;
      this.viewMode = 0;
      this.rebuild();
    } else {
      this.scrollEditorToLine(side, padIndex > 0 ? padIndex : line);
    }
    this.scheduleEditorFocus(side, padIndex > 0 ? padIndex : line);
  }

  private handleUnifiedTextClick(row: UnifiedRow, index: number, event?: ClickEvent): void {
    if (this.mouseDragged || Date.now() < this.suppressClickUntil) {
      return;
    }
    const side: number = this.unifiedRowSide(row);
    if (this.isShiftPressed(event) || !this.canEditSide(side)) {
      this.handleRowClick(index, event);
      return;
    }
    const lineNo: number = side === 0 ? row.leftNo : row.rightNo;
    // 统一视图没有并排的两个编辑区，点击文字时切到并排并定位到对应行。
    this.openEditorAt(side, lineNo > 0 ? lineNo : 1);
  }

  private clearEditorFocusTimer(): void {
    if (this.editorFocusTimer >= 0) {
      clearTimeout(this.editorFocusTimer);
      this.editorFocusTimer = -1;
    }
  }

  private scheduleEditorFocus(side: number, lineNo: number): void {
    this.clearEditorFocusTimer();
    this.editorFocusTimer = setTimeout(() => {
      this.editorFocusTimer = -1;
      if (this.disposed || this.viewMode !== 0 || !this.isEditLayout()) {
        return;
      }
      this.scrollEditorToLine(side, lineNo);
      try {
        this.getUIContext().getFocusController().requestFocus(
          side === 0 ? 'diffEditorLeft' : 'diffEditorRight');
      } catch (e) {
        // 设备不支持显式聚焦时，点击编辑区同样可以输入。
      }
    }, 80);
  }

  private handleGutterClick(index: number, event?: ClickEvent): void {
    this.handleRowClick(index, event);
  }

  private updateChangeMarks(): void {
    this.changeStartSet.clear();
    this.blockNumberByStart.clear();
    for (let i = 0; i < this.changeRowIndexes.length; i++) {
      const index: number = this.changeRowIndexes[i];
      this.changeStartSet.add(index);
      this.blockNumberByStart.set(index, i + 1);
    }
  }

  private blockNumberForIndex(index: number): number {
    let number: number = 0;
    for (let i = 0; i < this.changeRowIndexes.length; i++) {
      if (this.changeRowIndexes[i] <= index) {
        number = i + 1;
      } else {
        break;
      }
    }
    return number;
  }

  private blockNumberAt(index: number): number {
    const value: number | undefined = this.blockNumberByStart.get(index);
    return value === undefined ? 0 : value;
  }

  private hasSelection(): boolean {
    return this.allRowsSelected || (this.selectionStart >= 0 && this.selectionEnd >= 0);
  }

  private isIndexSelected(index: number): boolean {
    return this.allRowsSelected ||
      (this.hasSelection() && index >= this.selectionStart && index <= this.selectionEnd);
  }

  private isSelectableIndex(index: number): boolean {
    if (this.viewMode === 1) {
      if (index < 0 || index >= this.unifiedRows.length) {
        return false;
      }
      const type: DiffRowType = this.unifiedRows[index].type;
      return type === DiffRowType.Added || type === DiffRowType.Removed ||
        type === DiffRowType.Modified;
    }
    if (index < 0 || index >= this.displayRows.length) {
      return false;
    }
    const type: DiffRowType = this.displayRows[index].type;
    return type === DiffRowType.Added || type === DiffRowType.Removed ||
      type === DiffRowType.Modified;
  }

  private rowIdAt(index: number): number {
    if (this.viewMode === 1) {
      return index >= 0 && index < this.unifiedRows.length ? this.unifiedRows[index].sourceRowId : -1;
    }
    return index >= 0 && index < this.displayRows.length ? this.displayRows[index].id : -1;
  }

  private clearSelection(): void {
    this.selectionStart = -1;
    this.selectionEnd = -1;
    this.selectionAnchor = -1;
    this.allRowsSelected = false;
    this.mouseSelecting = false;
    this.mouseLastIndex = -1;
    this.mouseDragged = false;
    this.suppressClickUntil = 0;
  }

  private selectSingle(index: number): void {
    if (!this.isSelectableIndex(index)) {
      return;
    }
    this.allRowsSelected = false;
    this.selectionStart = index;
    this.selectionEnd = index;
    this.selectionAnchor = index;
  }

  private selectRange(start: number, end: number): void {
    if (!this.isSelectableIndex(start) || !this.isSelectableIndex(end)) {
      return;
    }
    this.allRowsSelected = false;
    if (start <= end) {
      this.selectionStart = start;
      this.selectionEnd = end;
    } else {
      this.selectionStart = end;
      this.selectionEnd = start;
    }
  }

  private extendSelection(index: number): void {
    if (!this.isSelectableIndex(index)) {
      return;
    }
    if (this.selectionAnchor < 0 || !this.isSelectableIndex(this.selectionAnchor)) {
      this.selectionAnchor = index;
    }
    this.selectRange(this.selectionAnchor, index);
  }

  private selectAllRows(): void {
    const total: number = this.viewMode === 1 ? this.unifiedRows.length : this.displayRows.length;
    let first: number = -1;
    let last: number = -1;
    for (let i = 0; i < total; i++) {
      if (this.isSelectableIndex(i)) {
        if (first < 0) {
          first = i;
        }
        last = i;
      }
    }
    if (first < 0) {
      this.clearSelection();
      return;
    }
    this.allRowsSelected = true;
    this.selectionStart = first;
    this.selectionEnd = last;
    this.selectionAnchor = first;
    this.mouseSelecting = false;
    this.mouseLastIndex = -1;
    this.mouseDragged = false;
    this.suppressClickUntil = 0;
  }

  private isShiftPressed(event?: ClickEvent | MouseEvent): boolean {
    if (!event || !event.getModifierKeyState) {
      return false;
    }
    try {
      return event.getModifierKeyState(['Shift']);
    } catch (e) {
      return false;
    }
  }

  private handleRowClick(index: number, event?: ClickEvent): void {
    if (!this.isSelectableIndex(index)) {
      return;
    }
    if (this.mouseDragged || Date.now() < this.suppressClickUntil) {
      return;
    }
    if (this.isShiftPressed(event)) {
      this.extendSelection(index);
      return;
    }
    if (this.selectionStart === index && this.selectionEnd === index) {
      this.clearSelection();
    } else {
      this.selectSingle(index);
    }
  }

  private rowIndexAt(x: number, y: number): number {
    try {
      const info = this.scroller.getVisibleListContentInfo(x, y);
      return info.index;
    } catch (e) {
      return -1;
    }
  }

  private eventRowIndex(event: MouseEvent): number {
    // 冒泡后的 event.x/event.y 可能仍以子组件为基准，统一换算成 List 局部坐标。
    const localY: number = event.windowY - this.listWindowY;
    return this.rowIndexAt(4, localY);
  }

  private finishMouseSelection(): void {
    if (this.mouseDragged) {
      this.suppressClickUntil = Date.now() + 300;
    }
    this.mouseSelecting = false;
    this.mouseLastIndex = -1;
    this.mouseDragged = false;
  }

  private handleListMouse(event?: MouseEvent): void {
    if (!event) {
      return;
    }
    if (event.action === MouseAction.Release || event.action === MouseAction.CANCEL) {
      this.finishMouseSelection();
      return;
    }
    if (event.action === MouseAction.Press) {
      if (event.button !== MouseButton.Left) {
        return;
      }
      const index: number = this.eventRowIndex(event);
      if (!this.isSelectableIndex(index)) {
        return;
      }
      if (!this.isShiftPressed(event)) {
        this.selectionAnchor = index;
      } else if (this.selectionAnchor < 0) {
        this.selectionAnchor = index;
      }
      this.allRowsSelected = false;
      this.mouseSelecting = true;
      this.mouseLastIndex = index;
      this.mouseDragged = false;
      return;
    }
    if (event.action !== MouseAction.Move || !this.mouseSelecting) {
      return;
    }
    const index: number = this.eventRowIndex(event);
    if (!this.isSelectableIndex(index) || index === this.mouseLastIndex) {
      return;
    }
    this.extendSelection(index);
    this.mouseLastIndex = index;
    this.mouseDragged = true;
    this.suppressClickUntil = Date.now() + 300;
  }

  private handleMouseLifecycle(event?: MouseEvent): void {
    if (!event) {
      return;
    }
    if (event.action === MouseAction.Release || event.action === MouseAction.CANCEL) {
      this.finishMouseSelection();
    }
  }

  private showSyncAt(index: number): boolean {
    if (!this.canPatchText() || !this.isSelectableIndex(index)) {
      return false;
    }
    if (this.hasSelection()) {
      return index === this.selectionStart;
    }
    return this.changeStartSet.has(index);
  }

  private actionBarLabel(index: number): string {
    if (this.allRowsSelected) {
      return '同步整个文件';
    }
    if (this.hasSelection()) {
      return '同步所选行';
    }
    const blockNo: number = this.blockNumberAt(index);
    return blockNo > 0 ? `差异块 ${blockNo}` : '差异块';
  }

  private confirmActionAt(index: number, toRight: boolean): void {
    if (this.syncing || !this.canPatchText()) {
      return;
    }
    if (this.hasSelection()) {
      const startId: number = this.rowIdAt(this.selectionStart);
      const endId: number = this.rowIdAt(this.selectionEnd);
      if (startId < 0 || endId < 0) {
        return;
      }
      this.applyBufferPatch(startId, toRight, false, endId);
      return;
    }
    const rowId: number = this.rowIdAt(index);
    if (rowId < 0) {
      return;
    }
    this.applyBufferPatch(rowId, toRight, true);
  }

  private displayIndexForRowId(rowId: number): number {
    if (this.viewMode === 1) {
      for (let i = 0; i < this.unifiedRows.length; i++) {
        if (this.unifiedRows[i].sourceRowId === rowId) {
          return i;
        }
      }
    } else {
      for (let i = 0; i < this.displayRows.length; i++) {
        if (this.displayRows[i].id === rowId) {
          return i;
        }
      }
    }
    return 0;
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.dirtyNotified = false;
    this.focusedSide = 0;
    this.editorLine = 1;
    this.leftCaretOffset = 0;
    this.rightCaretOffset = 0;
    this.leftScrollMarks = [];
    this.rightScrollMarks = [];
    this.leftSelStartLine = 0;
    this.leftSelEndLine = 0;
    this.rightSelStartLine = 0;
    this.rightSelEndLine = 0;
    this.leftSelActive = false;
    this.rightSelActive = false;
    this.leftEditorReady = false;
    this.rightEditorReady = false;
    this.leftFillInFlight = false;
    this.rightFillInFlight = false;
    this.leftPad = new EditorPad();
    this.rightPad = new EditorPad();
    this.padVersion = 0;
    this.leftLineNoCacheVersion = -1;
    this.leftLineNoCacheText = '';
    this.rightLineNoCacheVersion = -1;
    this.rightLineNoCacheText = '';
    this.leftHViewport = 0;
    this.rightHViewport = 0;
    this.leftHOffset = 0;
    this.rightHOffset = 0;
    this.leftHDragBase = 0;
    this.rightHDragBase = 0;
    this.hScrollRelaySide = -1;
    this.hatchTile = undefined;
    this.listViewportWidth = 0;
    this.listMaxCells = 0;
    this.pendingFileCopy = 0;
    this.clearEditorFocusTimer();
    const clamped: number = FontSettings.clamp(this.diffFontSize);
    if (clamped !== this.diffFontSize) {
      this.diffFontSize = clamped;
    }
    const groupSize: number = BinarySettings.normalize(this.binaryGroupSize);
    if (groupSize !== this.binaryGroupSize) {
      this.binaryGroupSize = groupSize;
    }
    try {
      const defaultDisplay = display.getDefaultDisplaySync();
      const vpWidth: number = defaultDisplay.width / defaultDisplay.densityPixels;
      this.viewportWidth = vpWidth;
      this.viewMode = vpWidth < 760 ? 1 : 0;
    } catch (e) {
      this.viewMode = 0;
    }
    this.buffersLoaded = false;
    this.ensureBuffersLoaded();
    this.ensureHatchTile();
    // 空白对比打开后就是要输入内容，手机上也不要停在只读的统一视图。
    if (this.isBlankPair()) {
      this.viewMode = 0;
    }
    // 左侧缺失或不可编辑时，默认把焦点和状态栏指向可编辑的一侧。
    this.focusedSide = this.canEditSide(0) || !this.canEditSide(1) ? 0 : 1;
    this.onEditDirtyChange(false);
    this.rebuild();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.clearEditorFocusTimer();
    this.clearEditorDiffTimer();
    this.leftEditorReady = false;
    this.rightEditorReady = false;
    if (this.hatchTile !== undefined) {
      this.hatchTile.release();
      this.hatchTile = undefined;
    }
    AppStorage.setOrCreate('diffEditSaving', false);
    this.binarySource.dispose();
  }

  private rebuild(focusIndex: number = 0): void {
    this.clearSelection();
    this.changeStartSet.clear();
    this.blockNumberByStart.clear();
    if (this.session.isBinary) {
      this.displayRows = [];
      this.unifiedRows = [];
      this.displayTruncated = false;
      this.binarySource.configure(this.session, this.onlyChanges, this.binaryGroupSize);
      this.changeRowIndexes = this.binarySource.changeIndexes();
      this.currentChange = this.changeRowIndexes.length > 0 ? 1 : 0;
      try {
        this.scroller.scrollToIndex(0, false);
      } catch (e) {
        // 首次渲染时 List 尚未绑定 Scroller，忽略即可。
      }
      return;
    }
    if (this.isEditLayout()) {
      // 编辑视图始终显示完整文件，差异块索引必须基于完整行，不能受“仅差异”过滤影响。
      this.displayRows = this.session.rows;
      this.displayTruncated = false;
      this.unifiedRows = [];
      this.binarySource.dispose();
      this.changeRowIndexes = TextDiffEngine.changeIndexes(this.session.rows);
      this.updateChangeMarks();
      this.currentChange = this.changeRowIndexes.length > 0 ? 1 : 0;
      // 编辑器还没挂载好时也先把补齐行模型建出来，行号栏和高度第一次渲染就是对的。
      this.rebuildPadsFromRows();
      return;
    }
    this.binarySource.dispose();
    let rows: Array<DiffRow> = this.onlyChanges ?
      TextDiffEngine.filterWithContext(this.session.rows, 2) : this.session.rows;
    this.displayTruncated = rows.length > this.displayLimit;
    if (this.displayTruncated) {
      rows = rows.slice(0, this.displayLimit);
    }
    this.displayRows = rows;

    if (this.viewMode === 1) {
      this.unifiedRows = TextDiffEngine.toUnified(rows);
      this.changeRowIndexes = TextDiffEngine.unifiedChangeIndexes(this.unifiedRows);
    } else {
      this.unifiedRows = [];
      this.changeRowIndexes = TextDiffEngine.changeIndexes(rows);
    }
    // 关闭自动换行时列表按最长行横向展开，这里先量出最长行宽度。
    this.recomputeListMaxCells();
    this.updateChangeMarks();
    this.currentChange = this.changeRowIndexes.length > 0 ? 1 : 0;
    if (focusIndex > 0 && this.changeRowIndexes.length > 0) {
      const blockNo: number = this.blockNumberForIndex(focusIndex);
      if (blockNo > 0) {
        this.currentChange = blockNo;
      }
    }
    let targetIndex: number = focusIndex > 0 ? focusIndex : 0;
    const total: number = this.viewMode === 1 ? this.unifiedRows.length : this.displayRows.length;
    if (targetIndex >= total) {
      targetIndex = Math.max(0, total - 1);
    }
    try {
      this.scroller.scrollToIndex(targetIndex, false);
    } catch (e) {
      // 首次渲染时 List 尚未绑定 Scroller，忽略即可。
    }
  }

  private jump(delta: number): void {
    const count: number = this.changeRowIndexes.length;
    if (count === 0) {
      return;
    }
    let next: number = this.currentChange - 1 + delta;
    if (next < 0) {
      next = count - 1;
    }
    if (next >= count) {
      next = 0;
    }
    this.currentChange = next + 1;
    if (this.isEditLayout()) {
      this.scrollEditorsToChange(next);
      return;
    }
    try {
      this.scroller.scrollToIndex(this.changeRowIndexes[next], true, ScrollAlign.CENTER);
    } catch (e) {
      // 忽略越界。
    }
  }

  /**
   * 把两侧编辑器同时滚到指定差异块附近。两侧编辑器按差异行补齐后逐行对齐，
   * 同一个差异块在两侧补齐行序列中的位置相同，因此按行位置同时滚动两侧；
   * 不能各自按本侧行号定位——纯新增块 leftNo 为 0、纯删除块 rightNo 为 0，
   * 行号为 0 的一侧会完全不滚，表现为“点击下一个差异时只有一边滑动”。
   */
  private scrollEditorsToChange(changeIndex: number): void {
    if (changeIndex < 0 || changeIndex >= this.changeRowIndexes.length) {
      return;
    }
    const rowIndex: number = this.changeRowIndexes[changeIndex];
    if (rowIndex < 0 || rowIndex >= this.session.rows.length) {
      return;
    }
    const row: DiffRow = this.session.rows[rowIndex];
    const padIndex: number = this.padIndexForRow(rowIndex);
    if (padIndex > 0) {
      if (this.canEditSide(0)) {
        this.scrollEditorToLine(0, padIndex);
      }
      if (this.canEditSide(1)) {
        this.scrollEditorToLine(1, padIndex);
      }
    }
    // 把光标移到当前侧该块的首行，随后点中间箭头合并的就是刚跳到的这一块。
    const side: number = this.editFocusSide();
    const lineNo: number = side === 0 ? row.leftNo : row.rightNo;
    if (lineNo > 0 && this.canEditSide(side) && this.editorReadyForSide(side)) {
      const padIndex: number = this.padIndexOfRealLine(side, lineNo);
      const starts: Array<number> = this.lineStartsForSide(side);
      const offset: number = padIndex >= 1 && padIndex <= starts.length ?
        starts[padIndex - 1] : this.padForSide(side).totalLength;
      this.setCaretOffsetForSide(side, offset);
      this.editorLine = lineNo;
      try {
        this.controllerForSide(side).setCaretOffset(offset);
      } catch (e) {
        // 编辑器尚未就绪时忽略。
      }
    }
  }

  /** 差异行（session.rows 下标）在补齐行序列中的位置（1 基）；折叠的分隔行不算行。 */
  private padIndexForRow(rowIndex: number): number {
    const rows: Array<DiffRow> = this.session.rows;
    let index: number = 0;
    for (let i = 0; i <= rowIndex && i < rows.length; i++) {
      if (rows[i].type !== DiffRowType.Separator) {
        index += 1;
      }
    }
    return index;
  }

  private editFocusSide(): number {
    if (this.canEditSide(this.focusedSide)) {
      return this.focusedSide;
    }
    return this.canEditSide(0) ? 0 : 1;
  }

  /**
   * 合并的源行：优先取源侧光标所在的差异行，光标停在相同行时退回当前差异块首行。
   */
  private mergeRowIndexForSide(side: number): number {
    const rows: Array<DiffRow> = this.session.rows;
    let lineNo: number = side === 0 ? this.leftSelStartLine : this.rightSelStartLine;
    if (lineNo <= 0 && side === this.editFocusSide()) {
      lineNo = this.editorLine;
    }
    if (lineNo > 0) {
      for (let i = 0; i < rows.length; i++) {
        const no: number = side === 0 ? rows[i].leftNo : rows[i].rightNo;
        if (no === lineNo && rows[i].type !== DiffRowType.Equal) {
          return i;
        }
      }
    }
    if (this.changeRowIndexes.length === 0) {
      return -1;
    }
    const block: number = Math.max(0, Math.min(this.currentChange - 1,
      this.changeRowIndexes.length - 1));
    return this.changeRowIndexes[block];
  }

  /**
   * 有多行选区的侧：优先当前聚焦侧，其次另一侧；没有多行选区时返回 -1。
   */
  private selectionActive(side: number): boolean {
    return side === 0 ? this.leftSelActive : this.rightSelActive;
  }

  /**
   * 有非空选区的侧：优先当前聚焦侧，其次另一侧；光标停在某行（空选区）不算。
   * 单行选区也返回该侧，调用方据此只合并那一行。
   */
  private activeSelectionSide(): number {
    const focus: number = this.editFocusSide();
    const other: number = focus === 0 ? 1 : 0;
    if (this.selectionLineRange(focus)[0] > 0 && this.selectionActive(focus)) {
      return focus;
    }
    if (this.selectionLineRange(other)[0] > 0 && this.selectionActive(other)) {
      return other;
    }
    return -1;
  }

  private selectionIsFull(): boolean {
    const side: number = this.activeSelectionSide();
    if (side < 0) {
      return false;
    }
    const range: Array<number> = this.selectionLineRange(side);
    return range[0] <= 1 && range[1] >= this.bufferLineCount(side);
  }

  /** 只在屏幕正中显示一对箭头（Ctrl+A 全选时）。 */
  private showCenteredMerge(): boolean {
    return this.canPatchText() && this.selectionIsFull();
  }

  /** 有选区时箭头只出现在选区首行；返回 0 表示按差异块逐个显示。 */
  private selectionSlotLine(): number {
    if (this.showCenteredMerge()) {
      return 0;
    }
    const side: number = this.activeSelectionSide();
    if (side < 0) {
      return 0;
    }
    return this.selectionLineRange(side)[0];
  }

  /**
   * 合并栏里的箭头：→ 以左侧为源写入右侧，← 以右侧为源写入左侧。
   * 粒度：全选时整文件；有选区时只合并所选行；否则只合并 rowId 所在的差异块。
   */
  private mergeAtSlot(rowId: number, toRight: boolean): void {
    if (!this.canPatchText() || this.syncing) {
      return;
    }
    if (this.selectionIsFull()) {
      this.applyWholeFileCopy(toRight);
      return;
    }
    const side: number = this.activeSelectionSide();
    if (side >= 0) {
      const range: Array<number> = this.selectionLineRange(side);
      if (range[0] === range[1]) {
        this.mergeSingleLine(side, range[0], toRight);
        return;
      }
      this.mergeLineRange(side, range[0], range[1], toRight);
      return;
    }
    if (rowId > 0) {
      this.applyBufferPatch(rowId, toRight, true);
      return;
    }
    const index: number = this.mergeRowIndexForSide(toRight ? 0 : 1);
    if (index < 0) {
      this.syncError = true;
      this.syncNotice = '没有可合并的差异块。';
      return;
    }
    this.applyBufferPatch(this.session.rows[index].id, toRight, true);
  }

  /**
   * 中间合并栏的布局：每个差异块首行一对箭头；有选区时改在选区首行显示一对；
   * 末尾补足空白，使中间栏的最大滚动偏移和编辑器一致。
   */
  private mergeSlots(): Array<MergeSlot> {
    const slots: Array<MergeSlot> = [];
    // 全选时箭头画在屏幕正中（不在滚动内容里）；不产出任何项，中间栏保持空内容。
    if (!this.canPatchText() || this.showCenteredMerge()) {
      return slots;
    }
    // 两侧行距一致，合并栏取任一侧的实测行距即可。
    const lineHeight: number = this.editorAdvance(0);
    const anchors: Array<number> = [];
    const ids: Array<number> = [];
    const single: number = this.selectionSlotLine();
    if (single > 0) {
      // 选区行号是真实行号，编辑器里还要换算成补齐占位后的行位置。
      const selSide: number = this.activeSelectionSide();
      const padIndex: number = selSide >= 0 ? this.padIndexOfRealLine(selSide, single) : 0;
      if (padIndex > 0) {
        anchors.push(padIndex);
        ids.push(0);
      }
    }
    if (anchors.length === 0) {
      const rows: Array<DiffRow> = this.session.rows;
      let rowIndex: number = 0;
      for (let i = 0; i < rows.length; i++) {
        if (rows[i].type === DiffRowType.Separator) {
          continue;
        }
        rowIndex += 1;
        if (!this.changeStartSet.has(i)) {
          continue;
        }
        // 编辑器逐行按差异行补齐，非分隔行序号即箭头所在的行位置。
        anchors.push(rowIndex);
        ids.push(rows[i].id);
      }
    }
    // 一个块一组箭头，只占一行：这样箭头永远不会挤进别的块的行。
    let cursor: number = 1;
    for (let i = 0; i < anchors.length; i++) {
      const line: number = Math.max(anchors[i], cursor);
      const slot: MergeSlot = new MergeSlot();
      slot.gap = (line - cursor) * lineHeight;
      slot.rowId = ids[i];
      slots.push(slot);
      cursor = line + 1;
    }
    return slots;
  }

  /** 中间栏内容总高度：至少和编辑器内容等高，否则滚动到末尾时中间栏会提前停住。 */
  private mergeContentHeight(): number {
    const total: number = Math.max(this.editorContentHeight(0), this.editorContentHeight(1));
    const flow: number = this.mergeSlots().length * this.editorAdvance(0);
    return Math.max(total, flow);
  }

  private editorHeaderHeight(): number {
    return 24;
  }

  private alignMergeScroller(y: number): void {
    const offset: number = y > 0 ? y : 0;
    try {
      this.mergeScroller.scrollTo({ xOffset: 0, yOffset: offset, animation: false });
    } catch (e) {
      // 中间栏未挂载时忽略。
    }
  }

  private alignMergeScrollerFromEditors(): void {
    let y: number = 0;
    try {
      y = this.scrollerForSide(this.editFocusSide()).currentOffset().yOffset;
    } catch (e) {
      return;
    }
    this.alignMergeScroller(y);
  }

  /** 选中单行时只合并该行，不扩展到它所在的差异块。 */
  private mergeSingleLine(side: number, line: number, toRight: boolean): void {
    const rows: Array<DiffRow> = this.session.rows;
    for (let i = 0; i < rows.length; i++) {
      const no: number = side === 0 ? rows[i].leftNo : rows[i].rightNo;
      if (no !== line) {
        continue;
      }
      if (rows[i].type === DiffRowType.Equal) {
        break;
      }
      this.applyBufferPatch(rows[i].id, toRight, false);
      return;
    }
    this.syncError = true;
    this.syncNotice = '所选行没有差异。';
  }

  private mergeLineRange(side: number, startLine: number, endLine: number,
    toRight: boolean): void {
    const rows: Array<DiffRow> = this.session.rows;
    let firstId: number = 0;
    let lastId: number = 0;
    for (let i = 0; i < rows.length; i++) {
      const no: number = side === 0 ? rows[i].leftNo : rows[i].rightNo;
      if (no >= startLine && no <= endLine) {
        if (firstId === 0) {
          firstId = rows[i].id;
        }
        lastId = rows[i].id;
      }
    }
    if (firstId === 0 || lastId === 0) {
      this.syncError = true;
      this.syncNotice = '所选范围没有可合并的行。';
      return;
    }
    this.applyBufferPatch(firstId, toRight, false, lastId);
  }

  private selectionLineRange(side: number): Array<number> {
    let start: number = side === 0 ? this.leftSelStartLine : this.rightSelStartLine;
    let end: number = side === 0 ? this.leftSelEndLine : this.rightSelEndLine;
    if (start <= 0) {
      return [0, 0];
    }
    if (end < start) {
      const swap: number = start;
      start = end;
      end = swap;
    }
    return [start, end];
  }

  private rowLeftColor(type: DiffRowType): string {
    if (type === DiffRowType.Removed) {
      return AppTheme.removedBg;
    }
    if (type === DiffRowType.Modified) {
      return AppTheme.modifiedLeftBg;
    }
    return '#00000000';
  }

  private rowRightColor(type: DiffRowType): string {
    if (type === DiffRowType.Added) {
      return AppTheme.addedBg;
    }
    if (type === DiffRowType.Modified) {
      return AppTheme.modifiedRightBg;
    }
    return '#00000000';
  }

  private unifiedBg(type: DiffRowType): string {
    if (type === DiffRowType.Added) {
      return AppTheme.addedBg;
    }
    if (type === DiffRowType.Removed) {
      return AppTheme.removedBg;
    }
    if (type === DiffRowType.Separator) {
      return AppTheme.bgElevated;
    }
    return '#00000000';
  }

  private signColor(type: DiffRowType): string {
    if (type === DiffRowType.Added) {
      return AppTheme.addedText;
    }
    if (type === DiffRowType.Removed) {
      return AppTheme.removedText;
    }
    return AppTheme.textFaint;
  }

  private segmentColor(seg: DiffSegment, left: boolean): string {
    if (!seg.changed) {
      return left ? AppTheme.text : AppTheme.text;
    }
    return left ? AppTheme.removedText : AppTheme.addedText;
  }

  private binaryByteColor(byte: BinaryByte, left: boolean): string {
    if (byte.changed && byte.present) {
      return left ? AppTheme.removedText : AppTheme.addedText;
    }
    return byte.present ? AppTheme.text : AppTheme.textFaint;
  }

  private binaryAsciiColor(byte: BinaryByte, left: boolean): string {
    if (byte.changed && byte.present) {
      return left ? AppTheme.removedText : AppTheme.addedText;
    }
    return byte.present ? AppTheme.textDim : AppTheme.textFaint;
  }

  private binarySideColor(row: BinaryRow, left: boolean): string {
    if (left) {
      return row.leftChanged ? AppTheme.removedBg : '#00000000';
    }
    return row.rightChanged ? AppTheme.addedBg : '#00000000';
  }

  private binaryOffsetColor(row: BinaryRow): string {
    return row.changed ? AppTheme.gutterTextActive : AppTheme.gutterText;
  }

  private headline(): string {
    if (this.session.isBinary) {
      if (this.session.leftMissing || this.session.rightMissing) {
        return '仅一侧存在';
      }
      if (this.session.binaryEqual) {
        return '二进制内容相同';
      }
      if (this.session.binaryDiffBytes > 0) {
        return `${this.session.binaryDiffBytes} 字节不同`;
      }
      return '二进制内容不同';
    }
    if (this.session.message.length > 0 && this.session.rows.length === 0) {
      return '无法比较';
    }
    if (this.isBlankPair()) {
      return '空白对比';
    }
    if (this.session.stats.changed > 0) {
      return `${this.session.stats.changed} 处差异`;
    }
    return '内容相同';
  }

  /**
   * 新建空文件对比刚打开、两侧都还没有内容。
   */
  private isBlankPair(): boolean {
    return this.session.scratchLeft && this.session.scratchRight &&
      this.session.stats.changed === 0 && this.session.stats.unchanged === 0;
  }

  private headlineColor(): string {
    if (this.session.isBinary) {
      return this.session.binaryEqual ? AppTheme.addedText : AppTheme.removedText;
    }
    if (this.session.message.length > 0 && this.session.rows.length === 0) {
      return AppTheme.removedText;
    }
    if (this.isBlankPair()) {
      return AppTheme.textDim;
    }
    if (this.session.stats.changed > 0) {
      return AppTheme.modifiedText;
    }
    return AppTheme.addedText;
  }

  build() {
    Column() {
      this.topBar()
      // 文件信息卡片与顶部文件名重复，全屏时不显示。
      if (!this.fullscreen) {
        this.fileInfo()
      }
      if (this.syncNotice.length > 0) {
        this.notice(this.syncNotice,
          this.syncError ? AppTheme.removedText : AppTheme.addedText,
          this.syncError ? AppTheme.removedBg : AppTheme.addedBg)
      }
      if (this.session.warning.length > 0) {
        this.notice(this.session.warning, AppTheme.modifiedText, AppTheme.modifiedLeftBg)
      }
      if (this.displayTruncated && !this.isEditLayout()) {
        this.notice(`差异内容较大，仅显示前 ${this.displayLimit} 行。可使用“仅差异”查看关键内容。`,
          AppTheme.modifiedText, AppTheme.modifiedLeftBg)
      }
      if (this.isEditLayout()) {
        // 两侧都还是空白时不必提示“内容完全相同”。
        if (this.session.isIdentical && this.session.stats.unchanged > 0) {
          this.identicalPanel()
        }
        this.editorBody()
      } else if (this.session.isBinary) {
        if (this.session.binaryEqual || this.session.leftMissing || this.session.rightMissing ||
          this.session.binaryRangeCount === 0 || this.binarySource.totalCount() === 0) {
          this.binaryPanel()
        } else if (this.onlyChanges && this.binarySource.totalCount() === 0) {
          this.emptyPanel('没有差异')
        } else {
          this.binaryDiffView()
        }
      } else if (this.session.rows.length === 0 && this.session.message.length > 0) {
        this.emptyPanel(this.session.message)
      } else {
        if (this.session.isIdentical && this.session.stats.unchanged > 0) {
          this.identicalPanel()
        }
        if (this.onlyChanges && this.displayRows.length === 0) {
          this.emptyPanel('没有差异')
        } else if (this.displayRows.length > 0) {
          this.diffList()
        } else {
          this.emptyPanel(this.isBlankPair() ? '空白对比：切换到并排视图即可编辑' : '文件为空')
        }
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppTheme.bg)
    .keyboardShortcut('a', [ModifierKey.CTRL], () => {
      if (this.isEditLayout()) {
        this.selectAllEditorText();
      } else {
        this.selectAllRows();
      }
    })
    .keyboardShortcut('s', [ModifierKey.CTRL], () => {
      this.saveAllDirty();
    })
    // 2in1 / 外接键盘上按 F11 切换全屏，和绝大多数编辑器一致。
    .keyboardShortcut(FunctionKey.F11, [], () => {
      this.onToggleFullscreen();
    })
    .onMouse((event?: MouseEvent) => {
      this.handleMouseLifecycle(event);
    })
    .onHover((isHover: boolean) => {
      if (!isHover) {
        this.mouseSelecting = false;
        this.mouseLastIndex = -1;
        this.mouseDragged = false;
      }
    })
  }

  @Builder
  topBar() {
    Row({ space: 10 }) {
      Text('‹')
        .fontSize(26)
        .fontColor(AppTheme.text)
        .width(36)
        .height(36)
        .textAlign(TextAlign.Center)
        .borderRadius(18)
        .backgroundColor(AppTheme.bgPanel)
        .onClick(() => {
          this.requestBackFromDiff();
        })
      Column({ space: 2 }) {
        Text(`${this.session.leftLabel}  ↔  ${this.session.rightLabel}`)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppTheme.text)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (!this.fullscreen) {
          Text(this.headline())
            .fontSize(11)
            .fontColor(this.headlineColor())
        }
      }
      // 文件名不再独占剩余宽度：工具栏按钮上移到同一行，与“退出全屏”对齐，
      // 文件名过长时省略，剩余空间留给可横向滚动的工具栏。
      .constraintSize({ maxWidth: '40%' })
      .alignItems(HorizontalAlign.Start)

      // 统计与摘要属于“其他信息”，全屏时不显示。
      if (!this.fullscreen) {
        if (this.session.isBinary) {
          Row({ space: 6 }) {
            Text(this.session.leftMissing || this.session.rightMissing ? '仅一侧存在' :
              `差异 ${this.session.binaryDiffBytes} B`)
              .fontSize(11)
              .fontColor(this.session.binaryEqual ? AppTheme.addedText : AppTheme.removedText)
            Text(`A ${Format.size(this.session.binaryLeftSize)}`)
              .fontSize(10)
              .fontColor(AppTheme.textDim)
            Text(`B ${Format.size(this.session.binaryRightSize)}`)
              .fontSize(10)
              .fontColor(AppTheme.textDim)
          }
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .backgroundColor(AppTheme.bgPanel)
          .borderRadius(6)
        } else {
          Row({ space: 6 }) {
            Text(`+${this.session.stats.added}`)
              .fontSize(11)
              .fontColor(AppTheme.addedText)
            Text(`−${this.session.stats.removed}`)
              .fontSize(11)
              .fontColor(AppTheme.removedText)
            Text(`≠${this.session.stats.modified}`)
              .fontSize(11)
              .fontColor(AppTheme.modifiedText)
          }
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .backgroundColor(AppTheme.bgPanel)
          .borderRadius(6)
        }
      }

      // 功能按钮上移到顶栏中间，与“退出全屏”同一行垂直对齐；空间不足时可横向滚动。
      this.actionToolbar()

      // 全屏时页面隐藏应用页头（标签栏保留），统计等信息也不再显示，退出按钮始终在这里。
      Text(this.fullscreen ? '退出全屏' : '全屏')
        .fontSize(11)
        .fontColor(this.fullscreen ? '#FFFFFF' : AppTheme.text)
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
        .backgroundColor(this.fullscreen ? AppTheme.accent : AppTheme.bgPanel)
        .borderRadius(6)
        .onClick(() => {
          this.onToggleFullscreen();
        })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 10, bottom: 8 })
  }

  @Builder
  fileInfo() {
    Row({ space: 8 }) {
      Column({ space: 3 }) {
        Text(this.session.leftLabel.length > 0 ? this.session.leftLabel : '左侧文件')
          .fontSize(12)
          .fontColor(this.session.leftMissing ? AppTheme.removedText : AppTheme.text)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.session.leftDetail.length > 0 ? this.session.leftDetail : '未选择')
          .fontSize(10)
          .fontColor(AppTheme.textFaint)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .padding(8)
      .backgroundColor(AppTheme.bgElevated)
      .borderRadius(6)

      Column({ space: 3 }) {
        Text(this.session.rightLabel.length > 0 ? this.session.rightLabel : '右侧文件')
          .fontSize(12)
          .fontColor(this.session.rightMissing ? AppTheme.removedText : AppTheme.text)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.session.rightDetail.length > 0 ? this.session.rightDetail : '未选择')
          .fontSize(10)
          .fontColor(AppTheme.textFaint)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .padding(8)
      .backgroundColor(AppTheme.bgElevated)
      .borderRadius(6)
    }
    .width('100%')
    .padding({ left: 12, right: 12, bottom: 8 })
  }

  @Builder
  actionToolbar() {
    Scroll() {
      Row({ space: 8 }) {
        if (this.hasUnsavedChanges()) {
          Text(this.syncing ? '保存中…' : '保存')
            .fontSize(11)
            .fontColor(this.syncing ? AppTheme.textFaint : '#FFFFFF')
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .backgroundColor(this.syncing ? AppTheme.bgHover : AppTheme.accent)
            .borderRadius(6)
            .enabled(!this.syncing)
            .onClick(() => {
              this.saveAllDirty();
            })
          Text(this.pendingFileCopy > 0 ? '整文件待保存' :
            (this.scratchUnsaved() ? '未保存 · 保存时选择路径' : '未保存'))
            .fontSize(11)
            .fontColor(AppTheme.modifiedText)
            .padding({ left: 8, right: 8, top: 6, bottom: 6 })
            .backgroundColor(AppTheme.modifiedLeftBg)
            .borderRadius(6)
        }
        if (this.isEditLayout()) {
          if (!this.fullscreen) {
            Text(this.syncing ? '正在保存…' :
              `${this.sideLabel(this.focusedSide)} · 第 ${this.editorLine} 行`)
              .fontSize(11)
              .fontColor(this.syncing ? AppTheme.textFaint : AppTheme.text)
              .padding({ left: 2, right: 2, top: 6, bottom: 6 })
          }
          if (this.changeRowIndexes.length > 0) {
            Text('上一处')
              .fontSize(11)
              .fontColor(AppTheme.text)
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor(AppTheme.bgInput)
              .borderRadius(6)
              .onClick(() => {
                this.jump(-1);
              })
            Text(`${this.currentChange}/${this.changeRowIndexes.length}`)
              .fontSize(11)
              .fontColor(AppTheme.textDim)
              .padding({ top: 6, bottom: 6 })
            Text('下一处')
              .fontSize(11)
              .fontColor(AppTheme.text)
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor(AppTheme.bgInput)
              .borderRadius(6)
              .onClick(() => {
                this.jump(1);
              })
          }
          // 操作提示属于“其他信息”，全屏时不显示。
          if (!this.fullscreen) {
            Text('每个差异块中间的箭头单独合并该块；选中一行只合并该行，选中多行合并所选行；Ctrl+A 全选后在屏幕正中合并整文件 · Ctrl+S 保存')
              .fontSize(11)
              .fontColor(AppTheme.accent)
              .padding({ left: 8, right: 8, top: 6, bottom: 6 })
              .backgroundColor(AppTheme.accentSoft)
              .borderRadius(6)
          }
        } else if (this.canPatchText()) {
          this.fileSyncButtons()
          if (!this.fullscreen) {
            Text(this.canEditAnySide() ?
              '行号或符号选择行；切到并排可直接编辑；箭头或块首操作栏同步' :
              '中间箭头/块首操作栏同步；拖动或 Shift+点击选择多行，Ctrl+A 全选')
              .fontSize(11)
              .fontColor(AppTheme.textDim)
              .padding({ left: 8, right: 8, top: 6, bottom: 6 })
              .backgroundColor(AppTheme.bgPanel)
              .borderRadius(6)
          }
          if (this.hasSelection()) {
            Text('取消选择')
              .fontSize(11)
              .fontColor(AppTheme.text)
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor(AppTheme.bgInput)
              .borderRadius(6)
              .onClick(() => {
                this.clearSelection();
              })
          }
        } else if (this.canCopyWholeFile()) {
          if (!this.fullscreen && !this.session.isBinary && this.session.textTruncated) {
            Text('文件过大 · 仅整文件同步')
              .fontSize(11)
              .fontColor(AppTheme.modifiedText)
              .padding({ left: 8, right: 8, top: 6, bottom: 6 })
              .backgroundColor(AppTheme.modifiedLeftBg)
              .borderRadius(6)
          }
          this.fileSyncButtons()
        }

        if (this.session.isBinary) {
          // “N 个区块”属于统计信息，全屏时不显示；“每组”分组按钮是功能，保留。
          if (!this.fullscreen) {
            Text(`二进制 · ${this.session.binaryRangeCount} 个区块`)
              .fontSize(11)
              .fontColor(AppTheme.textDim)
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor(AppTheme.bgInput)
              .borderRadius(6)
          }

          Text('每组')
            .fontSize(11)
            .fontColor(AppTheme.textDim)
            .padding({ left: 2, right: 2, top: 6, bottom: 6 })

          Row({ space: 0 }) {
            ForEach(BinarySettings.GROUP_OPTIONS, (size: number) => {
              Text(`${size}B`)
                .fontSize(11)
                .fontColor(this.binaryGroupSize === size ? '#FFFFFF' : AppTheme.textDim)
                .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                .backgroundColor(this.binaryGroupSize === size ? AppTheme.accent : '#00000000')
                .borderRadius(5)
                .onClick(() => {
                  this.changeGroupSize(size);
                })
            }, (size: number) => size.toString())
          }
          .padding(2)
          .backgroundColor(AppTheme.bgInput)
          .borderRadius(7)
        }

        Row({ space: 0 }) {
          Text('并排')
            .fontSize(11)
            .fontColor(this.viewMode === 0 ? '#FFFFFF' : AppTheme.textDim)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(this.viewMode === 0 ? AppTheme.accent : '#00000000')
            .borderRadius(5)
            .onClick(() => {
              this.setViewMode(0);
            })
          Text('统一')
            .fontSize(11)
            .fontColor(this.viewMode === 1 ? '#FFFFFF' : AppTheme.textDim)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(this.viewMode === 1 ? AppTheme.accent : '#00000000')
            .borderRadius(5)
            .onClick(() => {
              this.setViewMode(1);
            })
        }
        .padding(2)
        .backgroundColor(AppTheme.bgInput)
        .borderRadius(7)

        Text('字号')
          .fontSize(11)
          .fontColor(AppTheme.textDim)
          .padding({ left: 2, right: 2, top: 6, bottom: 6 })

        Row({ space: 0 }) {
          Text('A−')
            .fontSize(11)
            .fontColor(this.diffFontSize > FontSettings.MIN_SIZE ? AppTheme.text : AppTheme.textFaint)
            .width(30)
            .height(28)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.changeFontSize(-1);
            })
          Text(`${this.diffFontSize}`)
            .fontSize(11)
            .fontColor(AppTheme.textDim)
            .width(24)
            .height(28)
            .textAlign(TextAlign.Center)
          Text('A+')
            .fontSize(11)
            .fontColor(this.diffFontSize < FontSettings.MAX_SIZE ? AppTheme.text : AppTheme.textFaint)
            .width(30)
            .height(28)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.changeFontSize(1);
            })
        }
        .padding(1)
        .backgroundColor(AppTheme.bgInput)
        .borderRadius(6)

        if (!this.session.isBinary && !this.isEditLayout()) {
          Text(`换行 ${this.wrapLines ? '开' : '关'}`)
            .fontSize(11)
            .fontColor(this.wrapLines ? AppTheme.text : AppTheme.textDim)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(this.wrapLines ? AppTheme.accentSoft : AppTheme.bgInput)
            .borderRadius(6)
            .onClick(() => {
              this.wrapLines = !this.wrapLines;
            })
        }

        // 仅差异和按块跳转只作用于差异列表，编辑视图里两侧内容始终完整显示。
        if (!this.isEditLayout()) {
          Text('仅差异')
            .fontSize(11)
            .fontColor(this.onlyChanges ? '#FFFFFF' : AppTheme.textDim)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(this.onlyChanges ? AppTheme.accent : AppTheme.bgInput)
            .borderRadius(6)
            .onClick(() => {
              this.onlyChanges = !this.onlyChanges;
              this.rebuild();
            })

          Text('上一处')
            .fontSize(11)
            .fontColor(this.changeRowIndexes.length > 0 ? AppTheme.text : AppTheme.textFaint)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(AppTheme.bgInput)
            .borderRadius(6)
            .onClick(() => {
              this.jump(-1);
            })

          Text(`${this.currentChange}/${this.changeRowIndexes.length}`)
            .fontSize(11)
            .fontColor(AppTheme.textDim)
            .padding({ top: 6, bottom: 6 })

          Text('下一处')
            .fontSize(11)
            .fontColor(this.changeRowIndexes.length > 0 ? AppTheme.text : AppTheme.textFaint)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(AppTheme.bgInput)
            .borderRadius(6)
            .onClick(() => {
              this.jump(1);
            })
        }
      }
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    // 顶栏中间的弹性区域：占满文件名与“退出全屏”之间的剩余宽度，内容超出时横向滚动。
    .layoutWeight(1)
  }

  @Builder
  editorBody() {
    Row() {
      this.editorPane(0)
      this.mergeGutter()
      this.editorPane(1)
    }
    .width('100%')
    .layoutWeight(1)
    .alignItems(VerticalAlign.Top)
  }

  /**
   * 两文件中间的合并栏：默认每个差异块首行一对箭头；有选区时只在选区首行显示一对；
   * Ctrl+A 全选时改为屏幕正中一对。← 用右侧内容覆盖左侧，→ 反之。
   */
  @Builder
  mergeGutter() {
    Column() {
      Row() {
      }
      .width('100%')
      .height(this.editorHeaderHeight())
      Stack({ alignContent: Alignment.Center }) {
        Scroll(this.mergeScroller) {
          Column() {
            // 每一项都是一整组箭头，不再有“空白项 / 条件分支”，
            // 避免 ForEach 复用空项时把上一项的箭头重复画出来。
            ForEach(this.mergeSlots(), (slot: MergeSlot, index: number) => {
              this.mergeArrowPair(slot.rowId, slot.gap)
            }, (slot: MergeSlot, index: number) => `${index}-${slot.rowId}-${slot.gap}`)
          }
          .width('100%')
          .height(this.mergeContentHeight())
        }
        .width('100%')
        .height('100%')
        .scrollable(ScrollDirection.Vertical)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.None)
        .enableScrollInteraction(false)
        .align(Alignment.TopStart)

        if (this.showCenteredMerge()) {
          this.mergeArrowPair(0, 0)
        }
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width(this.editorGutterWidth())
    .height('100%')
    .backgroundColor(AppTheme.bgElevated)
  }

  @Builder
  mergeArrowPair(rowId: number, gap: number) {
    // 一个差异块一组箭头，两个箭头并排在同一行里。
    Row({ space: 2 }) {
      this.mergeArrowChip(false, rowId)
      this.mergeArrowChip(true, rowId)
    }
    .width(this.editorGutterWidth() - 4)
    .height(this.editorAdvance(0))
    .justifyContent(FlexAlign.Center)
    .margin({ top: gap })
    .opacity(this.syncing ? 0.5 : 1)
    .enabled(!this.syncing)
  }

  @Builder
  mergeArrowChip(toRight: boolean, rowId: number) {
    Text(toRight ? '→' : '←')
      .width(15)
      .height(this.editorAdvance(0) - 2)
      .fontSize(Math.max(9, this.diffFontSize - 2))
      .fontWeight(FontWeight.Bold)
      .fontColor(AppTheme.accent)
      .textAlign(TextAlign.Center)
      .backgroundColor(AppTheme.accentSoft)
      .borderRadius(3)
      .onClick(() => {
        this.mergeAtSlot(rowId, toRight);
      })
  }

  @Builder
  editorPane(side: number) {
    Column() {
      if (this.canEditSide(side)) {
        Row() {
          Text(this.sideLabel(side))
            .fontSize(11)
            .fontColor(this.focusedSide === side ? AppTheme.text : AppTheme.textDim)
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          if (side === 0 ? this.leftDirty : this.rightDirty) {
            Text('未保存')
              .fontSize(10)
              .fontColor(AppTheme.modifiedText)
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .backgroundColor(AppTheme.modifiedLeftBg)
              .borderRadius(4)
          }
        }
        .width('100%')
        .height(this.editorHeaderHeight())
        .padding({ left: 2 })
        .justifyContent(FlexAlign.Start)
        .backgroundColor(this.focusedSide === side ? AppTheme.bgPanel : AppTheme.bg)
        Stack({ alignContent: Alignment.BottomStart }) {
          Scroll(this.scrollerForSide(side)) {
            Row() {
              Column() {
                Text(this.editorLineNumbers(side))
                  .width('100%')
                  .fontSize(Math.max(9, this.diffFontSize - 2))
                  .fontFamily('monospace')
                  .lineHeight(`${this.editorAdvance(side)}vp`)
                  .fontColor(AppTheme.gutterText)
                  .textAlign(TextAlign.End)
              }
              .width(this.editorLineNoWidth(side))
              .height(this.editorContentHeight(side))
              .padding({ left: 2, right: 6, top: this.editorTextTopInset(), bottom: 0 })
              .backgroundColor(AppTheme.gutterBg)
              .alignItems(HorizontalAlign.End)
              .justifyContent(FlexAlign.Start)
              Scroll(this.hScrollerForSide(side)) {
                Stack() {
                  this.editorRich(side)
                  // 预留空位铺斜线底纹（VS Code 风格）并挡住触摸：
                  // 点不到空位行就放不了光标、选不了内容；滑动仍由外层滚动接管。
                  ForEach(this.placeholderRuns(side), (run: PlaceholderRun) => {
                    if (this.hatchTile !== undefined) {
                      Row() {
                      }
                      .width('100%')
                      .height(run.height)
                      .margin({ top: run.top })
                      .backgroundImage(this.hatchTile, ImageRepeat.XY)
                      .hitTestBehavior(HitTestMode.Block)
                    } else {
                      Row() {
                      }
                      .width('100%')
                      .height(run.height)
                      .margin({ top: run.top })
                      .backgroundColor(AppTheme.bgPanel)
                      .hitTestBehavior(HitTestMode.Block)
                    }
                  }, (run: PlaceholderRun) => `${run.top}-${run.height}`)
                 }
                 // Stack/横向 Scroll 都不设固定高度：跟随自适应的 RichEditor，
                 // 保证 RichEditor 始终拿到无约束的测量空间，高度如实反映内容。
                 .width(this.editorContentWidthForPane(side, this.editorPaneWidth()))
                 .alignContent(Alignment.TopStart)
               }
               .scrollable(ScrollDirection.Horizontal)
               .scrollBar(BarState.Off)
               .edgeEffect(EdgeEffect.Spring)
               .layoutWeight(1)
               .align(Alignment.TopStart)
              .onDidScroll(() => {
                this.syncHOffset(side);
              })
              .onAreaChange((oldValue: Area, newValue: Area) => {
                const width: number = Number(newValue.width);
                if (width > 0) {
                  this.setHViewportForSide(side, width);
                }
              })
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)
          }
          .width('100%')
          .height('100%')
          .scrollable(ScrollDirection.Vertical)
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring)
          .align(Alignment.TopStart)
          .onDidScroll(() => {
            this.onEditorScroll(side);
          })
          .onAreaChange((oldValue: Area, newValue: Area) => {
            const height: number = Number(newValue.height);
            if (height > 0) {
              this.setEditorViewportHeight(side, height);
            }
          })

          if (this.hThumbVisible(side)) {
            // 固定在面板底部的横向滑动条：内容横向滚动时系统自带滚动条贴在内容末尾，
            // 正常阅读位置根本看不到，这里改为始终悬浮在可视区底部、可直接拖动。
            Row() {
              Row() {
              }
              .width(this.hThumbWidth(side))
              .height(4)
              .borderRadius(2)
              .backgroundColor(AppTheme.textFaint)
              .opacity(0.9)
            }
            .height(14)
            .justifyContent(FlexAlign.Start)
            .margin({ left: 8 + this.hThumbOffset(side), right: 8, bottom: 4 })
            .gesture(PanGesture({ fingers: 1 })
              .onActionStart(() => {
                this.beginHDrag(side);
              })
              .onActionUpdate((event: GestureEvent) => {
                this.updateHDrag(side, event.offsetX);
              }))
          }
        }
        .width('100%')
        .layoutWeight(1)
      } else {
        Column() {
          Text(side === 0 ? '左侧文件不可编辑' : '右侧文件不可编辑')
            .fontSize(12)
            .fontColor(AppTheme.textDim)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      }
    }
    .layoutWeight(1)
    .height('100%')
  }

  @Builder
  editorRich(side: number) {
    if (side === 0) {
      RichEditor({ controller: this.leftEditorController })
        .id('diffEditorLeft')
        .width(this.editorContentWidthForPane(0, this.editorPaneWidth()))
        // 不设固定高度：随内容自适应，RichEditor 不会出现内部滚动，
        // 也就不会和外面的纵向 Scroll 抢滑动手势（faqs-arkui-667）。
        // 真实渲染高度由 onAreaChange 读回，作为行号栏高度、底纹定位的依据。
        .padding({ left: 6, right: 6, top: this.editorTextTopInset(), bottom: 0 })
        .backgroundColor(AppTheme.bg)
        .caretColor(AppTheme.accent)
        .border({ width: 0 })
        .enabled(!this.syncing)
        .onAreaChange((oldValue: Area, newValue: Area) => {
          const height: number = Number(newValue.height);
          if (height > 0 && Math.abs(height - this.editorRenderHeightForSide(0)) >= 0.5) {
            this.setEditorRenderHeight(0, height);
          }
        })
        .onReady(() => {
          this.onEditorReady(0);
        })
        .onDidChange((rangeBefore: TextRange, rangeAfter: TextRange) => {
          this.onEditorChanged(0);
        })
        .onSelectionChange((range: RichEditorRange) => {
          this.onEditorSelection(0, range);
        })
    } else {
      RichEditor({ controller: this.rightEditorController })
        .id('diffEditorRight')
        .width(this.editorContentWidthForPane(1, this.editorPaneWidth()))
        // 同左：不设固定高度，自适应内容，避免内部滚动抢手势（faqs-arkui-667）。
        .padding({ left: 6, right: 6, top: this.editorTextTopInset(), bottom: 0 })
        .backgroundColor(AppTheme.bg)
        .caretColor(AppTheme.accent)
        .border({ width: 0 })
        .enabled(!this.syncing)
        .onAreaChange((oldValue: Area, newValue: Area) => {
          const height: number = Number(newValue.height);
          if (height > 0 && Math.abs(height - this.editorRenderHeightForSide(1)) >= 0.5) {
            this.setEditorRenderHeight(1, height);
          }
        })
        .onReady(() => {
          this.onEditorReady(1);
        })
        .onDidChange((rangeBefore: TextRange, rangeAfter: TextRange) => {
          this.onEditorChanged(1);
        })
        .onSelectionChange((range: RichEditorRange) => {
          this.onEditorSelection(1, range);
        })
    }
  }

  @Builder
  fileSyncButtons() {
    Row({ space: 6 }) {
      Text('← 整文件')
        .fontSize(11)
        .fontColor(AppTheme.accent)
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
        .backgroundColor(AppTheme.accentSoft)
        .borderRadius(6)
        .opacity(this.syncing ? 0.5 : 1)
        .enabled(!this.syncing)
        .onClick(() => {
          this.applyWholeFileCopy(false);
        })
      Text('整文件 →')
        .fontSize(11)
        .fontColor(AppTheme.accent)
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
        .backgroundColor(AppTheme.accentSoft)
        .borderRadius(6)
        .opacity(this.syncing ? 0.5 : 1)
        .enabled(!this.syncing)
        .onClick(() => {
          this.applyWholeFileCopy(true);
        })
    }
  }

  @Builder
  notice(text: string, color: string, bg: string) {
    Row({ space: 8 }) {
      Text('!')
        .fontSize(11)
        .fontWeight(FontWeight.Bold)
        .fontColor(color)
        .width(18)
        .height(18)
        .textAlign(TextAlign.Center)
        .borderRadius(9)
        .backgroundColor(bg)
      Text(text)
        .fontSize(11)
        .fontColor(color)
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
    .backgroundColor(bg)
  }

  @Builder
  binaryPanel() {
    Column({ space: 12 }) {
      Text('◧')
        .fontSize(52)
        .fontColor(AppTheme.textDim)
      Text(this.session.message)
        .fontSize(14)
        .fontColor(AppTheme.text)
        .textAlign(TextAlign.Center)
      Row({ space: 8 }) {
        Text(this.session.binaryEqual ? '内容相同' :
          (this.session.leftMissing || this.session.rightMissing ? '仅一侧存在' : '内容不同'))
          .fontSize(12)
          .fontColor(this.session.binaryEqual ? AppTheme.addedText : AppTheme.removedText)
          .padding({ left: 12, right: 12, top: 5, bottom: 5 })
          .backgroundColor(this.session.binaryEqual ? AppTheme.addedBg : AppTheme.removedBg)
          .borderRadius(12)
      }
      Text(`左侧 ${this.session.leftDetail}   ·   右侧 ${this.session.rightDetail}`)
        .fontSize(11)
        .fontColor(AppTheme.textFaint)
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .padding(24)
  }

  @Builder
  binaryDiffView() {
    Column({ space: 0 }) {
      this.binarySummary()
      Scroll() {
        List({ scroller: this.scroller, space: 0 }) {
          LazyForEach(this.binarySource, (row: BinaryRow) => {
            ListItem() {
              this.binaryRowView(row)
            }
          }, (row: BinaryRow) => row.offset.toString())
        }
        .width(this.binaryContentWidth())
        .height('100%')
        .padding({ left: 12, right: 12, bottom: 12 })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring)
        .cachedCount(20)
      }
      .width('100%')
      .layoutWeight(1)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .layoutWeight(1)
  }

  @Builder
  binarySummary() {
    Row({ space: 10 }) {
      Text(this.session.binaryFirstDiff >= 0 ?
        `首个差异 ${BinaryDiffEngine.offsetLabel(this.session.binaryFirstDiff)}` : '无差异')
        .fontSize(11)
        .fontColor(AppTheme.modifiedText)
      Text(`差异 ${this.session.binaryDiffBytes} B`)
        .fontSize(11)
        .fontColor(AppTheme.textDim)
      Text(`${this.session.binaryRangeCount} 个区块`)
        .fontSize(11)
        .fontColor(AppTheme.textDim)
      Text(`每行 ${this.binaryBytesPerRow()} B`)
        .fontSize(11)
        .fontColor(AppTheme.textDim)
      Text(`${this.session.message}`)
        .fontSize(10)
        .fontColor(AppTheme.textFaint)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .textAlign(TextAlign.End)
    }
    .width('100%')
    .padding({ left: 12, right: 12, bottom: 6 })
  }

  @Builder
  binaryRowView(row: BinaryRow) {
    if (this.viewMode === 0) {
      this.binarySideRow(row)
    } else {
      this.binaryUnifiedRowView(row)
    }
  }

  @Builder
  binarySideRow(row: BinaryRow) {
    Row({ space: 0 }) {
      Text(BinaryDiffEngine.offsetLabel(row.offset))
        .width(this.binaryOffsetWidth())
        .fontSize(this.binaryFontSize())
        .lineHeight(this.lineHeightPx())
        .fontColor(this.binaryOffsetColor(row))
        .fontFamily('monospace')
        .textAlign(TextAlign.End)
        .padding({ left: 4, right: 4 })
      this.binarySidePane(row, true)
      this.binarySidePane(row, false)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
  }

  @Builder
  binarySidePane(row: BinaryRow, left: boolean) {
    Column({ space: 0 }) {
      Text() {
        ForEach(left ? row.leftBytes : row.rightBytes, (byte: BinaryByte, index: number) => {
          Span(byte.hex + (this.isGroupBoundary(index,
            left ? row.leftBytes.length : row.rightBytes.length) ? ' ' : ''))
            .fontColor(this.binaryByteColor(byte, left))
            .fontWeight(byte.changed ? FontWeight.Bold : FontWeight.Normal)
        }, (byte: BinaryByte, index: number) =>
          `${left}-${this.binaryGroupSize}-${index}-${byte.hex}-${byte.changed}`)
      }
      .fontSize(this.binaryFontSize())
      .lineHeight(this.binaryFontSize() + 4)
      .fontFamily('monospace')
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Clip })

      Text() {
        Span('|')
          .fontColor(AppTheme.textFaint)
        ForEach(left ? row.leftBytes : row.rightBytes, (byte: BinaryByte, index: number) => {
          Span(byte.ascii + (this.isGroupBoundary(index,
            left ? row.leftBytes.length : row.rightBytes.length) ? ' ' : ''))
            .fontColor(this.binaryAsciiColor(byte, left))
        }, (byte: BinaryByte, index: number) =>
          `${left}-ascii-${this.binaryGroupSize}-${index}-${byte.ascii}-${byte.changed}`)
        Span('|')
          .fontColor(AppTheme.textFaint)
      }
      .fontSize(this.binaryFontSize())
      .lineHeight(this.binaryFontSize() + 4)
      .fontFamily('monospace')
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Clip })
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 4, right: 2, top: 1, bottom: 1 })
    .backgroundColor(this.binarySideColor(row, left))
  }

  @Builder
  binaryUnifiedRowView(row: BinaryRow) {
    Column({ space: 0 }) {
      if (row.changed) {
        if (row.leftChanged) {
          this.binaryUnifiedLine(row, true)
        }
        if (row.rightChanged) {
          this.binaryUnifiedLine(row, false)
        }
      } else {
        this.binaryUnifiedLine(row, true)
      }
    }
    .width('100%')
  }

  @Builder
  binaryUnifiedLine(row: BinaryRow, left: boolean) {
    Row({ space: 0 }) {
      Text(BinaryDiffEngine.offsetLabel(row.offset))
        .width(this.binaryOffsetWidth())
        .fontSize(this.binaryFontSize())
        .lineHeight(this.lineHeightPx())
        .fontColor(this.binaryOffsetColor(row))
        .fontFamily('monospace')
        .textAlign(TextAlign.End)
        .padding({ left: 4, right: 4 })
      Text(row.changed ? (left ? '−' : '+') : ' ')
        .width(this.unifiedSignWidth())
        .fontSize(this.binaryFontSize())
        .fontColor(row.changed ?
          (left ? AppTheme.removedText : AppTheme.addedText) : AppTheme.textFaint)
        .textAlign(TextAlign.Center)
      Text() {
        ForEach(left ? row.leftBytes : row.rightBytes, (byte: BinaryByte, index: number) => {
          Span(byte.hex + (this.isGroupBoundary(index,
            left ? row.leftBytes.length : row.rightBytes.length) ? ' ' : ''))
            .fontColor(this.binaryByteColor(byte, left))
            .fontWeight(byte.changed ? FontWeight.Bold : FontWeight.Normal)
        }, (byte: BinaryByte, index: number) =>
          `${left}-${this.binaryGroupSize}-${index}-${byte.hex}-${byte.changed}`)
        Span(' ')
          .fontColor(AppTheme.textFaint)
        Span('|')
          .fontColor(AppTheme.textFaint)
        ForEach(left ? row.leftBytes : row.rightBytes, (byte: BinaryByte, index: number) => {
          Span(byte.ascii + (this.isGroupBoundary(index,
            left ? row.leftBytes.length : row.rightBytes.length) ? ' ' : ''))
            .fontColor(this.binaryAsciiColor(byte, left))
        }, (byte: BinaryByte, index: number) =>
          `${left}-ascii-${this.binaryGroupSize}-${index}-${byte.ascii}-${byte.changed}`)
        Span('|')
          .fontColor(AppTheme.textFaint)
      }
      .layoutWeight(1)
      .fontSize(this.binaryFontSize())
      .lineHeight(this.lineHeightPx())
      .fontFamily('monospace')
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Clip })
      .padding({ right: 8 })
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .backgroundColor(row.changed ?
      (left ? AppTheme.removedBg : AppTheme.addedBg) : '#00000000')
  }

  @Builder
  identicalPanel() {
    Row({ space: 8 }) {
      Text('✓')
        .fontSize(14)
        .fontColor(AppTheme.addedText)
      Text(`内容完全相同 · 共 ${this.session.stats.unchanged} 行`)
        .fontSize(12)
        .fontColor(AppTheme.addedText)
      Blank()
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .backgroundColor(AppTheme.addedBg)
  }

  @Builder
  emptyPanel(text: string) {
    Column({ space: 10 }) {
      Text('＝')
        .fontSize(40)
        .fontColor(AppTheme.textFaint)
      Text(text)
        .fontSize(13)
        .fontColor(AppTheme.textDim)
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .padding(24)
  }

  /** 只读差异列表关闭自动换行时的整体宽度：按两侧最长行估算，套横向滚动看完整行。 */
  private diffListWidth(): number {
    const viewport: number = this.listViewportWidth > 0 ?
      this.listViewportWidth : this.viewportWidth;
    const content: number = this.viewMode === 1 ?
      this.unifiedGutterWidth() * 2 + this.unifiedSignWidth() +
        this.listMaxCells * this.diffFontSize + 10 :
      (this.gutterWidth() + this.sideSignWidth() + 8) * 2 +
        this.listMaxCells * this.diffFontSize * 2 + this.syncGutterWidth();
    return Math.min(Math.max(viewport, content), 50000);
  }

  private listWidthForMode(): number {
    if (this.wrapLines) {
      return this.listViewportWidth > 0 ? this.listViewportWidth : this.viewportWidth;
    }
    return this.diffListWidth();
  }

  private recomputeListMaxCells(): void {
    let maxCells: number = 0;
    if (this.viewMode === 1) {
      const rows: Array<UnifiedRow> = this.unifiedRows;
      for (let i = 0; i < rows.length; i++) {
        const segments: Array<DiffSegment> = rows[i].segments;
        let cells: number = 0;
        for (let j = 0; j < segments.length; j++) {
          cells += lineCells(segments[j].text);
        }
        if (cells > maxCells) {
          maxCells = cells;
        }
      }
    } else {
      const rows: Array<DiffRow> = this.displayRows;
      for (let i = 0; i < rows.length; i++) {
        const row: DiffRow = rows[i];
        if (row.type === DiffRowType.Separator) {
          continue;
        }
        const left: number = lineCells(row.leftText);
        if (left > maxCells) {
          maxCells = left;
        }
        const right: number = lineCells(row.rightText);
        if (right > maxCells) {
          maxCells = right;
        }
      }
    }
    this.listMaxCells = maxCells;
  }

  @Builder
  diffList() {
    Scroll() {
      List({ scroller: this.scroller, space: 0 }) {
        if (this.viewMode === 0) {
          ForEach(this.displayRows, (row: DiffRow, index: number) => {
            ListItem() {
              this.sideItem(row, index)
            }
          }, (row: DiffRow) => row.id.toString())
        } else {
          ForEach(this.unifiedRows, (row: UnifiedRow, index: number) => {
            ListItem() {
              this.unifiedItem(row, index)
            }
          }, (row: UnifiedRow) => row.id.toString())
        }
      }
      .width(this.listWidthForMode())
      .height('100%')
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
      .cachedCount(20)
      // 从 List 层统一处理鼠标拖动，避免跨行拖动时事件被按下行捕获。
      .onMouse((event?: MouseEvent) => {
        this.handleListMouse(event);
      })
      // 记录 List 在窗口中的位置，用于把鼠标事件换算为 List 局部坐标。
      .onAreaChange((oldValue: Area, newValue: Area) => {
        this.listWindowY = Number(newValue.globalPosition.y);
      })
      // 拖动选择期间拦截列表滚动，避免选区和内容一起移动。
      .onScrollFrameBegin((offset: number) => {
        return { offsetRemain: this.mouseSelecting ? 0 : offset };
      })
      // 拖动选择行时暂时关闭列表滚动，避免滚动手势抢占鼠标拖动。
      .enableScrollInteraction(!this.mouseSelecting)
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.On)
    .edgeEffect(EdgeEffect.Spring)
    .width('100%')
    .layoutWeight(1)
    .align(Alignment.TopStart)
    .onAreaChange((oldValue: Area, newValue: Area) => {
      const width: number = Number(newValue.width);
      if (width > 0) {
        this.listViewportWidth = width;
      }
    })
  }

  @Builder
  sideItem(row: DiffRow, index: number) {
    this.sideRow(row, index)
  }

  @Builder
  unifiedItem(row: UnifiedRow, index: number) {
    Column({ space: 0 }) {
      if (this.showSyncAt(index)) {
        this.blockActionBar(index)
      }
      this.unifiedRowView(row, index)
    }
    .width('100%')
  }

  @Builder
  blockActionBar(index: number) {
    Row({ space: 6 }) {
      Text(this.actionBarLabel(index))
        .fontSize(10)
        .fontColor(AppTheme.textDim)
      Blank()
      Text('← 左侧')
        .fontSize(10)
        .fontColor(AppTheme.accent)
        .padding({ left: 8, right: 8, top: 2, bottom: 2 })
        .backgroundColor(AppTheme.accentSoft)
        .borderRadius(5)
        .opacity(this.syncing ? 0.5 : 1)
        .enabled(!this.syncing)
        .onClick(() => {
          this.confirmActionAt(index, false);
        })
      Text('右侧 →')
        .fontSize(10)
        .fontColor(AppTheme.accent)
        .padding({ left: 8, right: 8, top: 2, bottom: 2 })
        .backgroundColor(AppTheme.accentSoft)
        .borderRadius(5)
        .opacity(this.syncing ? 0.5 : 1)
        .enabled(!this.syncing)
        .onClick(() => {
          this.confirmActionAt(index, true);
        })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 2, bottom: 2 })
    .backgroundColor(AppTheme.bgPanel)
  }

  @Builder
  centerSyncArrow(index: number, toRight: boolean) {
    Text(toRight ? '→' : '←')
      .width(this.syncArrowWidth())
      .height(this.lineHeightPx())
      .fontSize(Math.max(10, this.diffFontSize))
      .lineHeight(this.lineHeightPx())
      .fontWeight(FontWeight.Bold)
      .fontColor(AppTheme.accent)
      .textAlign(TextAlign.Center)
      .backgroundColor(AppTheme.accentSoft)
      .borderRadius(3)
      .margin({ left: 1, right: 1 })
      .opacity(this.syncing ? 0.5 : 1)
      .enabled(!this.syncing)
      .onClick(() => {
        this.confirmActionAt(index, toRight);
      })
  }

  @Builder
  syncGutter(index: number) {
    Column() {
      if (this.showSyncAt(index)) {
        Row({ space: 0 }) {
          this.centerSyncArrow(index, false)
          this.centerSyncArrow(index, true)
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
      }
    }
    .width(this.syncGutterWidth())
    // 固定为单行高度，避免百分比高度把整行撑高。
    .height(this.lineHeightPx())
    .justifyContent(FlexAlign.Start)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(this.isIndexSelected(index) ? AppTheme.accentSoft : AppTheme.bgElevated)
  }

  @Builder
  sideRow(row: DiffRow, index: number) {
    if (row.type === DiffRowType.Separator) {
      Row() {
        Text(row.leftText)
          .fontSize(this.separatorFontSize())
          .fontColor(AppTheme.separatorText)
      }
      .width('100%')
      .height(this.separatorHeight())
      .justifyContent(FlexAlign.Center)
      .backgroundColor(AppTheme.bgElevated)
    } else {
      Row() {
        this.leftPane(row, index)
        this.syncGutter(index)
        this.rightPane(row, index)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)
      .linearGradient({
        angle: 90,
        colors: [
          [this.rowLeftColor(row.type), 0.0],
          [this.rowLeftColor(row.type), 0.5],
          [this.rowRightColor(row.type), 0.5],
          [this.rowRightColor(row.type), 1.0]
        ]
      })
      .border({ width: this.isIndexSelected(index) ? 1 : 0, color: AppTheme.accent })
    }
  }

  @Builder
  leftPane(row: DiffRow, index: number) {
    Row({ space: 0 }) {
      Text(Format.lineNo(row.leftNo))
        .width(this.gutterWidth())
        .fontSize(this.gutterFontSize())
        .lineHeight(this.lineHeightPx())
        .fontColor(row.type === DiffRowType.Equal ? AppTheme.gutterText : AppTheme.gutterTextActive)
        .textAlign(TextAlign.End)
        .padding({ right: 6 })
        .onClick((event?: ClickEvent) => {
          this.handleGutterClick(index, event);
        })
      Text(row.type === DiffRowType.Removed || row.type === DiffRowType.Modified ? '−' : ' ')
        .width(this.sideSignWidth())
        .fontSize(this.diffFontSize)
        .lineHeight(this.lineHeightPx())
        .fontColor(AppTheme.removedText)
        .onClick((event?: ClickEvent) => {
          this.handleGutterClick(index, event);
        })
      Text() {
        ForEach(row.leftSegments, (seg: DiffSegment, index: number) => {
          Span(seg.text)
            .fontColor(this.segmentColor(seg, true))
            .fontWeight(seg.changed ? FontWeight.Bold : FontWeight.Normal)
        }, (seg: DiffSegment, index: number) => `${index}-${seg.changed}-${seg.text}`)
      }
      .layoutWeight(1)
      .constraintSize({ minHeight: this.lineHeightPx() })
      .fontSize(this.diffFontSize)
      .lineHeight(this.lineHeightPx())
      .fontColor(AppTheme.text)
      .maxLines(this.wrapLines ? 1000 : 1)
      .textOverflow({ overflow: this.wrapLines ? TextOverflow.Clip : TextOverflow.Ellipsis })
      .padding({ right: 8 })
      .onClick((event?: ClickEvent) => {
        this.handleTextClick(index, event);
      })
    }
    .layoutWeight(1)
    .alignItems(VerticalAlign.Top)
  }

  @Builder
  rightPane(row: DiffRow, index: number) {
    Row({ space: 0 }) {
      Text(Format.lineNo(row.rightNo))
        .width(this.gutterWidth())
        .fontSize(this.gutterFontSize())
        .lineHeight(this.lineHeightPx())
        .fontColor(row.type === DiffRowType.Equal ? AppTheme.gutterText : AppTheme.gutterTextActive)
        .textAlign(TextAlign.End)
        .padding({ right: 6 })
        .onClick((event?: ClickEvent) => {
          this.handleGutterClick(index, event);
        })
      Text(row.type === DiffRowType.Added || row.type === DiffRowType.Modified ? '+' : ' ')
        .width(this.sideSignWidth())
        .fontSize(this.diffFontSize)
        .lineHeight(this.lineHeightPx())
        .fontColor(AppTheme.addedText)
        .onClick((event?: ClickEvent) => {
          this.handleGutterClick(index, event);
        })
      Text() {
        ForEach(row.rightSegments, (seg: DiffSegment, index: number) => {
          Span(seg.text)
            .fontColor(this.segmentColor(seg, false))
            .fontWeight(seg.changed ? FontWeight.Bold : FontWeight.Normal)
        }, (seg: DiffSegment, index: number) => `${index}-${seg.changed}-${seg.text}`)
      }
      .layoutWeight(1)
      .constraintSize({ minHeight: this.lineHeightPx() })
      .fontSize(this.diffFontSize)
      .lineHeight(this.lineHeightPx())
      .fontColor(AppTheme.text)
      .maxLines(this.wrapLines ? 1000 : 1)
      .textOverflow({ overflow: this.wrapLines ? TextOverflow.Clip : TextOverflow.Ellipsis })
      .padding({ right: 8 })
      .onClick((event?: ClickEvent) => {
        this.handleTextClick(index, event);
      })
    }
    .layoutWeight(1)
    .alignItems(VerticalAlign.Top)
  }

  @Builder
  unifiedRowView(row: UnifiedRow, index: number) {
    if (row.type === DiffRowType.Separator) {
      Row() {
        Text(row.segments.length > 0 ? row.segments[0].text : '')
          .fontSize(this.separatorFontSize())
          .fontColor(AppTheme.separatorText)
      }
      .width('100%')
      .height(this.separatorHeight())
      .justifyContent(FlexAlign.Center)
      .backgroundColor(AppTheme.bgElevated)
    } else {
      Row({ space: 0 }) {
        Text(Format.lineNo(row.leftNo))
          .width(this.unifiedGutterWidth())
          .fontSize(this.gutterFontSize())
          .lineHeight(this.lineHeightPx())
          .fontColor(AppTheme.gutterText)
          .textAlign(TextAlign.End)
          .padding({ right: 4 })
          .onClick((event?: ClickEvent) => {
            this.handleGutterClick(index, event);
          })
        Text(Format.lineNo(row.rightNo))
          .width(this.unifiedGutterWidth())
          .fontSize(this.gutterFontSize())
          .lineHeight(this.lineHeightPx())
          .fontColor(AppTheme.gutterText)
          .textAlign(TextAlign.End)
          .padding({ right: 6 })
          .onClick((event?: ClickEvent) => {
            this.handleGutterClick(index, event);
          })
        Text(row.sign)
          .width(this.unifiedSignWidth())
          .fontSize(this.diffFontSize)
          .lineHeight(this.lineHeightPx())
          .fontColor(this.signColor(row.type))
          .textAlign(TextAlign.Center)
          .onClick((event?: ClickEvent) => {
            this.handleGutterClick(index, event);
          })
        Text() {
          ForEach(row.segments, (seg: DiffSegment, index: number) => {
            Span(seg.text)
              .fontColor(row.type === DiffRowType.Added ?
                (seg.changed ? AppTheme.addedText : AppTheme.text) :
                (seg.changed ? AppTheme.removedText : AppTheme.text))
              .fontWeight(seg.changed ? FontWeight.Bold : FontWeight.Normal)
          }, (seg: DiffSegment, index: number) => `${index}-${seg.changed}-${seg.text}`)
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: this.lineHeightPx() })
        .fontSize(this.diffFontSize)
        .lineHeight(this.lineHeightPx())
        .fontColor(AppTheme.text)
        .maxLines(this.wrapLines ? 1000 : 1)
        .textOverflow({ overflow: this.wrapLines ? TextOverflow.Clip : TextOverflow.Ellipsis })
        .padding({ right: 10 })
        .onClick((event?: ClickEvent) => {
          this.handleUnifiedTextClick(row, index, event);
        })
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)
      .backgroundColor(this.unifiedBg(row.type))
      .border({ width: this.isIndexSelected(index) ? 1 : 0, color: AppTheme.accent })
    }
  }
}
