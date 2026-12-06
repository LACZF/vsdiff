/**
 * 文件比较相关的数据模型。
 */
export enum DiffRowType {
  Equal = 0,
  Added = 1,
  Removed = 2,
  Modified = 3,
  Separator = 4
}

export enum DiffOpKind {
  Equal = 0,
  Delete = 1,
  Insert = 2
}

/**
 * 行内一个片段。changed 为 true 时表示该片段是新增/删除的词。
 */
export class DiffSegment {
  text: string = '';
  changed: boolean = false;

  static of(text: string, changed: boolean): DiffSegment {
    const segment = new DiffSegment();
    segment.text = text;
    segment.changed = changed;
    return segment;
  }
}

/**
 * 一行并排比较结果。不存在的一侧 lineNo 为 -1。
 */
export class DiffRow {
  private static nextId: number = 1;

  id: number = 0;
  leftNo: number = -1;
  rightNo: number = -1;
  leftText: string = '';
  rightText: string = '';
  type: DiffRowType = DiffRowType.Equal;
  leftSegments: Array<DiffSegment> = [];
  rightSegments: Array<DiffSegment> = [];

  static of(leftNo: number, rightNo: number, leftText: string, rightText: string,
    type: DiffRowType, leftSegments: Array<DiffSegment>, rightSegments: Array<DiffSegment>): DiffRow {
    const row = new DiffRow();
    row.id = DiffRow.nextId;
    DiffRow.nextId += 1;
    row.leftNo = leftNo;
    row.rightNo = rightNo;
    row.leftText = leftText;
    row.rightText = rightText;
    row.type = type;
    row.leftSegments = leftSegments;
    row.rightSegments = rightSegments;
    return row;
  }

  static separator(text: string): DiffRow {
    const row = new DiffRow();
    row.id = DiffRow.nextId;
    DiffRow.nextId += 1;
    row.type = DiffRowType.Separator;
    row.leftText = text;
    row.rightText = text;
    return row;
  }
}

/**
 * 统一视图中的一行。修改行会拆成“旧行 + 新行”两行。
 */
export class UnifiedRow {
  private static nextId: number = 1;

  id: number = 0;
  leftNo: number = -1;
  rightNo: number = -1;
  sign: string = ' ';
  type: DiffRowType = DiffRowType.Equal;
  segments: Array<DiffSegment> = [];
  /** 对应的并排 DiffRow.id；修改行拆出的两行共享同一个值。 */
  sourceRowId: number = 0;

  static of(leftNo: number, rightNo: number, sign: string, type: DiffRowType,
    segments: Array<DiffSegment>, sourceRowId: number = 0): UnifiedRow {
    const row = new UnifiedRow();
    row.id = UnifiedRow.nextId;
    UnifiedRow.nextId += 1;
    row.leftNo = leftNo;
    row.rightNo = rightNo;
    row.sign = sign;
    row.type = type;
    row.segments = segments;
    row.sourceRowId = sourceRowId;
    return row;
  }

  static separator(text: string, sourceRowId: number = 0): UnifiedRow {
    const row = new UnifiedRow();
    row.id = UnifiedRow.nextId;
    UnifiedRow.nextId += 1;
    row.type = DiffRowType.Separator;
    row.sign = '';
    row.segments = [DiffSegment.of(text, false)];
    row.sourceRowId = sourceRowId;
    return row;
  }
}

export class DiffStats {
  added: number = 0;
  removed: number = 0;
  modified: number = 0;
  unchanged: number = 0;

  get changed(): number {
    return this.added + this.removed + this.modified;
  }

  static of(rows: Array<DiffRow>): DiffStats {
    const stats = new DiffStats();
    for (let i = 0; i < rows.length; i++) {
      const type: DiffRowType = rows[i].type;
      if (type === DiffRowType.Added) {
        stats.added += 1;
      } else if (type === DiffRowType.Removed) {
        stats.removed += 1;
      } else if (type === DiffRowType.Modified) {
        stats.modified += 1;
      } else if (type === DiffRowType.Equal) {
        stats.unchanged += 1;
      }
    }
    return stats;
  }
}

/**
 * 二进制行内的一个字节。不存在的一侧 present 为 false，
 * 显示为 --，但仍保留固定宽度以保证左右对齐。
 */
export class BinaryByte {
  hex: string = '-- ';
  ascii: string = ' ';
  present: boolean = false;
  changed: boolean = false;

  static of(value: number, present: boolean, changed: boolean): BinaryByte {
    const byte = new BinaryByte();
    byte.present = present;
    byte.changed = changed;
    if (present) {
      let hex: string = value.toString(16).toUpperCase();
      if (hex.length < 2) {
        hex = '0' + hex;
      }
      byte.hex = hex + ' ';
      byte.ascii = value >= 32 && value <= 126 ? String.fromCharCode(value) : '.';
    }
    return byte;
  }
}

/**
 * 二进制比较中按偏移对齐的一行。每行固定包含若干个字节槽位，
 * 缺失的槽位显示为 --，以便并排和统一视图都能保持对齐。
 */
export class BinaryRow {
  private static nextId: number = 1;

  id: number = 0;
  offset: number = 0;
  leftBytes: Array<BinaryByte> = [];
  rightBytes: Array<BinaryByte> = [];
  leftChanged: boolean = false;
  rightChanged: boolean = false;
  changed: boolean = false;

  static of(offset: number, leftBytes: Array<BinaryByte>, rightBytes: Array<BinaryByte>,
    leftChanged: boolean, rightChanged: boolean, changed: boolean): BinaryRow {
    const row = new BinaryRow();
    row.id = BinaryRow.nextId;
    BinaryRow.nextId += 1;
    row.offset = offset;
    row.leftBytes = leftBytes;
    row.rightBytes = rightBytes;
    row.leftChanged = leftChanged;
    row.rightChanged = rightChanged;
    row.changed = changed;
    return row;
  }
}

/**
 * 二进制比较中的一个差异区块。offset 为文件中的字节偏移，span 为区块长度。
 * 区块只用于摘要、跳转和“仅差异”定位，完整内容由视图按需读取。
 */
export class BinaryRange {
  private static nextId: number = 1;

  id: number = 0;
  offset: number = 0;
  span: number = 0;

  static of(offset: number, span: number): BinaryRange {
    const range = new BinaryRange();
    range.id = BinaryRange.nextId;
    BinaryRange.nextId += 1;
    range.offset = offset;
    range.span = span;
    return range;
  }
}

/**
 * 一次文件比较的完整结果，供 DiffView 渲染。
 */
export class FileDiff {
  leftLabel: string = '';
  rightLabel: string = '';
  leftDetail: string = '';
  rightDetail: string = '';
  leftRef: string = '';
  rightRef: string = '';
  fromDirectory: boolean = false;

  rows: Array<DiffRow> = [];
  stats: DiffStats = new DiffStats();

  isBinary: boolean = false;
  binaryEqual: boolean = false;
  binaryLeftRef: string = '';
  binaryRightRef: string = '';
  binaryRanges: Array<BinaryRange> = [];
  binaryDiffBytes: number = 0;
  binaryFirstDiff: number = -1;
  binaryRangeCount: number = 0;
  binaryLeftSize: number = 0;
  binaryRightSize: number = 0;
  leftMissing: boolean = false;
  rightMissing: boolean = false;

  message: string = '';
  warning: string = '';
  /** 文本文件超过读取上限，只比较了前 8 MB。此时不提供按行/按块同步。 */
  textTruncated: boolean = false;
  /**
   * 该侧还没有用户指定的路径（新建空文件对比、历史文本记录）。
   * 保存时先让用户选择路径，之后该侧变成普通文件。
   */
  scratchLeft: boolean = false;
  scratchRight: boolean = false;
  /**
   * 这次比较由“新建空文件对比”产生。这类比较打开时两侧都没有路径，
   * 历史记录只能在保存成功后按实际写入的路径补记，
   * 所以编辑后重新比较的会话副本也要继续带着这个标记。
   */
  blankCompare: boolean = false;
  /** 空白对比补记后拿到的历史记录 id；再次保存时用它替换旧记录，避免历史里重复。 */
  historyId: string = '';

  get isIdentical(): boolean {
    if (this.isBinary) {
      return this.binaryEqual;
    }
    return this.stats.changed === 0;
  }

  /**
   * 复制比较结果。编辑缓冲区后用它替换 rows/stats，触发视图刷新。
   */
  clone(): FileDiff {
    const diff = new FileDiff();
    diff.leftLabel = this.leftLabel;
    diff.rightLabel = this.rightLabel;
    diff.leftDetail = this.leftDetail;
    diff.rightDetail = this.rightDetail;
    diff.leftRef = this.leftRef;
    diff.rightRef = this.rightRef;
    diff.fromDirectory = this.fromDirectory;
    diff.rows = this.rows;
    diff.stats = this.stats;
    diff.isBinary = this.isBinary;
    diff.binaryEqual = this.binaryEqual;
    diff.binaryLeftRef = this.binaryLeftRef;
    diff.binaryRightRef = this.binaryRightRef;
    diff.binaryRanges = this.binaryRanges;
    diff.binaryDiffBytes = this.binaryDiffBytes;
    diff.binaryFirstDiff = this.binaryFirstDiff;
    diff.binaryRangeCount = this.binaryRangeCount;
    diff.binaryLeftSize = this.binaryLeftSize;
    diff.binaryRightSize = this.binaryRightSize;
    diff.leftMissing = this.leftMissing;
    diff.rightMissing = this.rightMissing;
    diff.message = this.message;
    diff.warning = this.warning;
    diff.textTruncated = this.textTruncated;
    diff.scratchLeft = this.scratchLeft;
    diff.scratchRight = this.scratchRight;
    diff.blankCompare = this.blankCompare;
    diff.historyId = this.historyId;
    return diff;
  }
}

/**
 * 读取文本文件后的结果。
 */
export class LoadedText {
  text: string = '';
  size: number = 0;
  isBinary: boolean = false;
  truncated: boolean = false;
  error: string = '';
  encoding: string = 'utf-8';
  /** 原文件是否带 BOM；写回时保持原样。 */
  bom: boolean = false;
  /** 原文件的主要换行风格，写回时保持。 */
  lineEnding: string = '\n';
  /** 原文件末尾是否有换行。 */
  trailingNewline: boolean = false;
}

/**
 * 读取文件原始字节后的结果，用于二进制比较。
 */
export class LoadedBytes {
  bytes: Uint8Array = new Uint8Array(0);
  size: number = 0;
  truncated: boolean = false;
  error: string = '';
}
