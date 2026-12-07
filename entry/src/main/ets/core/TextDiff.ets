import {
  DiffOpKind,
  DiffRow,
  DiffRowType,
  DiffSegment,
  DiffStats,
  UnifiedRow
} from '../model/DiffModels';

class DiffOp {
  kind: DiffOpKind = DiffOpKind.Equal;
  text: string = '';

  static equal(text: string): DiffOp {
    const op = new DiffOp();
    op.kind = DiffOpKind.Equal;
    op.text = text;
    return op;
  }

  static del(text: string): DiffOp {
    const op = new DiffOp();
    op.kind = DiffOpKind.Delete;
    op.text = text;
    return op;
  }

  static ins(text: string): DiffOp {
    const op = new DiffOp();
    op.kind = DiffOpKind.Insert;
    op.text = text;
    return op;
  }
}

class WordDiffResult {
  left: Array<DiffSegment> = [];
  right: Array<DiffSegment> = [];
}

/** Myers 回溯中的一个操作：Equal/Delete 记 a 侧下标，Insert 记 b 侧下标。 */
class IdOp {
  kind: DiffOpKind = DiffOpKind.Equal;
  index: number = -1;
}

/** 两侧字符串序列驻留后的整数 id，比较时用整数等值代替字符串比较。 */
class InternedPair {
  aIds: Int32Array = new Int32Array(0);
  bIds: Int32Array = new Int32Array(0);
}

export class DiffRowsResult {
  rows: Array<DiffRow> = [];
  stats: DiffStats = new DiffStats();
}

/**
 * 基于 Myers 算法的行级/词级差异计算。
 * 为了在移动设备上保持可控的内存占用，带有差异步数上限；
 * 超过上限时退化为“整段替换”，仍然能给出稳定的结果。
 */
export class TextDiffEngine {
  private static readonly MAX_LINE_DIFF_STEPS: number = 2500;
  private static readonly MAX_WORD_DIFF_STEPS: number = 600;
  private static readonly MAX_TOKEN_LINE_LENGTH: number = 4000;

  static splitLines(text: string): Array<string> {
    if (text.length === 0) {
      return [];
    }
    let normalized: string = text;
    if (normalized.indexOf('\r') >= 0) {
      normalized = normalized.split('\r\n').join('\n');
      normalized = normalized.split('\r').join('\n');
    }
    const lines: Array<string> = normalized.split('\n');
    if (lines.length > 0 && lines[lines.length - 1].length === 0) {
      lines.pop();
    }
    return lines;
  }

  /**
   * 计算两个文件的比较结果，返回对齐后的行以及统计信息。
   */
  static compare(leftText: string, rightText: string): DiffRowsResult {
    const result = new DiffRowsResult();
    const leftLines: Array<string> = TextDiffEngine.splitLines(leftText);
    const rightLines: Array<string> = TextDiffEngine.splitLines(rightText);
    const ops: Array<DiffOp> = TextDiffEngine.buildOps(leftLines, rightLines);
    result.rows = TextDiffEngine.rowsFromOps(ops);
    result.stats = DiffStats.of(result.rows);
    return result;
  }

  private static buildOps(a: Array<string>, b: Array<string>): Array<DiffOp> {
    const n: number = a.length;
    const m: number = b.length;
    let prefix: number = 0;
    while (prefix < n && prefix < m && a[prefix] === b[prefix]) {
      prefix += 1;
    }
    let suffix: number = 0;
    while (suffix < n - prefix && suffix < m - prefix &&
      a[n - 1 - suffix] === b[m - 1 - suffix]) {
      suffix += 1;
    }

    const midA: Array<string> = a.slice(prefix, n - suffix);
    const midB: Array<string> = b.slice(prefix, m - suffix);
    let middleOps: Array<DiffOp> | undefined =
      TextDiffEngine.diffOps(midA, midB, TextDiffEngine.MAX_LINE_DIFF_STEPS);
    if (middleOps === undefined) {
      middleOps = TextDiffEngine.fallbackOps(midA, midB);
    }

    const ops: Array<DiffOp> = [];
    for (let i = 0; i < prefix; i++) {
      ops.push(DiffOp.equal(a[i]));
    }
    for (let i = 0; i < middleOps.length; i++) {
      ops.push(middleOps[i]);
    }
    for (let i = 0; i < suffix; i++) {
      ops.push(DiffOp.equal(a[n - suffix + i]));
    }
    return ops;
  }

  /**
   * 先把两侧行/词驻留为整数 id 再做 Myers 差异。
   * 热循环里每步都在比较元素，字符串比较远慢于整数等值，
   * 大文件（几千行、上万 token）时先把元素换成 Int32Array 能快一个量级。
   */
  private static diffOps(a: Array<string>, b: Array<string>, maxD: number): Array<DiffOp> | undefined {
    const pair: InternedPair = TextDiffEngine.internIds(a, b);
    const idOps: Array<IdOp> | undefined =
      TextDiffEngine.myersIds(pair.aIds, pair.bIds, maxD);
    if (idOps === undefined) {
      return undefined;
    }
    const ops: Array<DiffOp> = [];
    for (let i = 0; i < idOps.length; i++) {
      const idOp: IdOp = idOps[i];
      if (idOp.kind === DiffOpKind.Equal) {
        ops.push(DiffOp.equal(a[idOp.index]));
      } else if (idOp.kind === DiffOpKind.Delete) {
        ops.push(DiffOp.del(a[idOp.index]));
      } else {
        ops.push(DiffOp.ins(b[idOp.index]));
      }
    }
    return ops;
  }

  /** 把两侧行/词序列映射为整数 id：相同内容得到相同 id。 */
  private static internIds(a: Array<string>, b: Array<string>): InternedPair {
    const pair: InternedPair = new InternedPair();
    const ids: Map<string, number> = new Map<string, number>();
    const aIds: Int32Array = new Int32Array(a.length);
    for (let i = 0; i < a.length; i++) {
      const key: string = a[i];
      let id: number | undefined = ids.get(key);
      if (id === undefined) {
        id = ids.size;
        ids.set(key, id);
      }
      aIds[i] = id;
    }
    const bIds: Int32Array = new Int32Array(b.length);
    for (let i = 0; i < b.length; i++) {
      const key: string = b[i];
      let id: number | undefined = ids.get(key);
      if (id === undefined) {
        id = ids.size;
        ids.set(key, id);
      }
      bIds[i] = id;
    }
    pair.aIds = aIds;
    pair.bIds = bIds;
    return pair;
  }

  /**
   * Myers O(ND) 差异算法（整数 id 版）。返回 undefined 表示超过步数上限。
   * trace 只保留每一步 k 范围内需要回溯的值，内存占用约为 O(D^2)。
   */
  private static myersIds(a: Int32Array, b: Int32Array, maxD: number): Array<IdOp> | undefined {
    const n: number = a.length;
    const m: number = b.length;
    const max: number = n + m;
    if (max === 0) {
      return [];
    }
    const offset: number = max + 1;
    const v: Int32Array = new Int32Array(2 * max + 3);
    const traces: Array<Int32Array> = [];
    const limit: number = Math.min(max, maxD);
    let foundD: number = -1;

    for (let d = 0; d <= limit; d++) {
      const localOffset: number = d + 1;
      const snapshot: Int32Array = new Int32Array(2 * d + 3);
      for (let k = -d - 1; k <= d + 1; k++) {
        snapshot[k + localOffset] = v[k + offset];
      }
      traces.push(snapshot);

      for (let k = -d; k <= d; k += 2) {
        let x: number;
        if (k === -d || (k !== d && v[k - 1 + offset] < v[k + 1 + offset])) {
          x = v[k + 1 + offset];
        } else {
          x = v[k - 1 + offset] + 1;
        }
        let y: number = x - k;
        while (x < n && y < m && a[x] === b[y]) {
          x += 1;
          y += 1;
        }
        v[k + offset] = x;
        if (x >= n && y >= m) {
          foundD = d;
          break;
        }
      }
      if (foundD >= 0) {
        break;
      }
    }

    if (foundD < 0) {
      return undefined;
    }

    let x: number = n;
    let y: number = m;
    const reversed: Array<IdOp> = [];
    for (let depth = foundD; depth > 0; depth--) {
      const snapshot: Int32Array = traces[depth];
      const localOffset: number = depth + 1;
      const k: number = x - y;
      let prevK: number;
      if (k === -depth ||
        (k !== depth && snapshot[k - 1 + localOffset] < snapshot[k + 1 + localOffset])) {
        prevK = k + 1;
      } else {
        prevK = k - 1;
      }
      const prevX: number = snapshot[prevK + localOffset];
      const prevY: number = prevX - prevK;
      while (x > prevX && y > prevY) {
        const op = new IdOp();
        op.kind = DiffOpKind.Equal;
        op.index = x - 1;
        reversed.push(op);
        x -= 1;
        y -= 1;
      }
      if (x === prevX) {
        const op = new IdOp();
        op.kind = DiffOpKind.Insert;
        op.index = y - 1;
        reversed.push(op);
        y -= 1;
      } else {
        const op = new IdOp();
        op.kind = DiffOpKind.Delete;
        op.index = x - 1;
        reversed.push(op);
        x -= 1;
      }
    }
    while (x > 0 && y > 0) {
      const op = new IdOp();
      op.kind = DiffOpKind.Equal;
      op.index = x - 1;
      reversed.push(op);
      x -= 1;
      y -= 1;
    }
    while (x > 0) {
      const op = new IdOp();
      op.kind = DiffOpKind.Delete;
      op.index = x - 1;
      reversed.push(op);
      x -= 1;
    }
    while (y > 0) {
      const op = new IdOp();
      op.kind = DiffOpKind.Insert;
      op.index = y - 1;
      reversed.push(op);
      y -= 1;
    }
    reversed.reverse();
    return reversed;
  }

  private static fallbackOps(a: Array<string>, b: Array<string>): Array<DiffOp> {
    const ops: Array<DiffOp> = [];
    for (let i = 0; i < a.length; i++) {
      ops.push(DiffOp.del(a[i]));
    }
    for (let i = 0; i < b.length; i++) {
      ops.push(DiffOp.ins(b[i]));
    }
    return ops;
  }

  private static rowsFromOps(ops: Array<DiffOp>): Array<DiffRow> {
    const rows: Array<DiffRow> = [];
    let leftNo: number = 0;
    let rightNo: number = 0;
    let i: number = 0;

    while (i < ops.length) {
      const op: DiffOp = ops[i];
      if (op.kind === DiffOpKind.Equal) {
        leftNo += 1;
        rightNo += 1;
        rows.push(DiffRow.of(leftNo, rightNo, op.text, op.text, DiffRowType.Equal,
          [DiffSegment.of(op.text, false)], [DiffSegment.of(op.text, false)]));
        i += 1;
        continue;
      }

      const deletes: Array<string> = [];
      const inserts: Array<string> = [];
      while (i < ops.length && ops[i].kind !== DiffOpKind.Equal) {
        if (ops[i].kind === DiffOpKind.Delete) {
          deletes.push(ops[i].text);
        } else {
          inserts.push(ops[i].text);
        }
        i += 1;
      }

      const pairCount: number = Math.max(deletes.length, inserts.length);
      for (let j = 0; j < pairCount; j++) {
        const hasLeft: boolean = j < deletes.length;
        const hasRight: boolean = j < inserts.length;
        if (hasLeft && hasRight) {
          leftNo += 1;
          rightNo += 1;
          const wordDiff: WordDiffResult = TextDiffEngine.wordDiff(deletes[j], inserts[j]);
          rows.push(DiffRow.of(leftNo, rightNo, deletes[j], inserts[j],
            DiffRowType.Modified, wordDiff.left, wordDiff.right));
        } else if (hasLeft) {
          leftNo += 1;
          rows.push(DiffRow.of(leftNo, -1, deletes[j], '', DiffRowType.Removed,
            [DiffSegment.of(deletes[j], true)], []));
        } else {
          rightNo += 1;
          rows.push(DiffRow.of(-1, rightNo, '', inserts[j], DiffRowType.Added,
            [], [DiffSegment.of(inserts[j], true)]));
        }
      }
    }
    return rows;
  }

  private static wordDiff(left: string, right: string): WordDiffResult {
    const result = new WordDiffResult();
    if (left.length > TextDiffEngine.MAX_TOKEN_LINE_LENGTH ||
      right.length > TextDiffEngine.MAX_TOKEN_LINE_LENGTH) {
      result.left = [DiffSegment.of(left, true)];
      result.right = [DiffSegment.of(right, true)];
      return result;
    }

    const leftTokens: Array<string> = TextDiffEngine.tokenize(left);
    const rightTokens: Array<string> = TextDiffEngine.tokenize(right);
    const ops: Array<DiffOp> | undefined =
      TextDiffEngine.diffOps(leftTokens, rightTokens, TextDiffEngine.MAX_WORD_DIFF_STEPS);
    if (ops === undefined) {
      result.left = [DiffSegment.of(left, true)];
      result.right = [DiffSegment.of(right, true)];
      return result;
    }

    const leftParts: Array<DiffSegment> = [];
    const rightParts: Array<DiffSegment> = [];
    for (let i = 0; i < ops.length; i++) {
      const op: DiffOp = ops[i];
      if (op.kind === DiffOpKind.Equal) {
        TextDiffEngine.appendSegment(leftParts, op.text, false);
        TextDiffEngine.appendSegment(rightParts, op.text, false);
      } else if (op.kind === DiffOpKind.Delete) {
        TextDiffEngine.appendSegment(leftParts, op.text, true);
      } else {
        TextDiffEngine.appendSegment(rightParts, op.text, true);
      }
    }
    result.left = leftParts;
    result.right = rightParts;
    return result;
  }

  private static appendSegment(segments: Array<DiffSegment>, text: string, changed: boolean): void {
    if (text.length === 0) {
      return;
    }
    if (segments.length > 0 && segments[segments.length - 1].changed === changed) {
      segments[segments.length - 1].text += text;
      return;
    }
    segments.push(DiffSegment.of(text, changed));
  }

  private static tokenize(line: string): Array<string> {
    const tokens: Array<string> = [];
    let buffer: string = '';
    let mode: number = -1;
    for (let i = 0; i < line.length; i++) {
      const ch: string = line.charAt(i);
      const code: number = line.charCodeAt(i);
      if (TextDiffEngine.isCjk(code)) {
        if (buffer.length > 0) {
          tokens.push(buffer);
          buffer = '';
        }
        tokens.push(ch);
        mode = -1;
        continue;
      }
      let nextMode: number = 2;
      if (ch === ' ' || ch === '\t') {
        nextMode = 0;
      } else if (TextDiffEngine.isWordChar(code, ch)) {
        nextMode = 1;
      }
      if (mode >= 0 && nextMode !== mode) {
        if (buffer.length > 0) {
          tokens.push(buffer);
        }
        buffer = '';
      }
      buffer += ch;
      mode = nextMode;
    }
    if (buffer.length > 0) {
      tokens.push(buffer);
    }
    return tokens;
  }

  private static isWordChar(code: number, ch: string): boolean {
    if (ch === '_') {
      return true;
    }
    if (code >= 48 && code <= 57) {
      return true;
    }
    if (code >= 65 && code <= 90) {
      return true;
    }
    if (code >= 97 && code <= 122) {
      return true;
    }
    return code > 127;
  }

  private static isCjk(code: number): boolean {
    if (code >= 0x4E00 && code <= 0x9FFF) {
      return true;
    }
    if (code >= 0x3400 && code <= 0x4DBF) {
      return true;
    }
    if (code >= 0x3040 && code <= 0x30FF) {
      return true;
    }
    if (code >= 0xAC00 && code <= 0xD7AF) {
      return true;
    }
    return false;
  }

  /**
   * 转换到统一视图：修改行拆成旧行/新行。
   */
  static toUnified(rows: Array<DiffRow>): Array<UnifiedRow> {
    const result: Array<UnifiedRow> = [];
    for (let i = 0; i < rows.length; i++) {
      const row: DiffRow = rows[i];
      if (row.type === DiffRowType.Separator) {
        result.push(UnifiedRow.separator(row.leftText, row.id));
      } else if (row.type === DiffRowType.Equal) {
        result.push(UnifiedRow.of(row.leftNo, row.rightNo, ' ', DiffRowType.Equal, row.leftSegments, row.id));
      } else if (row.type === DiffRowType.Removed) {
        result.push(UnifiedRow.of(row.leftNo, -1, '−', DiffRowType.Removed, row.leftSegments, row.id));
      } else if (row.type === DiffRowType.Added) {
        result.push(UnifiedRow.of(-1, row.rightNo, '+', DiffRowType.Added, row.rightSegments, row.id));
      } else {
        result.push(UnifiedRow.of(row.leftNo, -1, '−', DiffRowType.Removed, row.leftSegments, row.id));
        result.push(UnifiedRow.of(-1, row.rightNo, '+', DiffRowType.Added, row.rightSegments, row.id));
      }
    }
    return result;
  }

  /**
   * 仅保留差异行及其上下文，并在折叠区域插入提示行。
   */
  static filterWithContext(rows: Array<DiffRow>, context: number): Array<DiffRow> {
    const include: Array<boolean> = [];
    let changeCount: number = 0;
    for (let i = 0; i < rows.length; i++) {
      include.push(false);
      if (rows[i].type !== DiffRowType.Equal && rows[i].type !== DiffRowType.Separator) {
        changeCount += 1;
      }
    }
    if (changeCount === 0) {
      return [];
    }
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].type === DiffRowType.Equal || rows[i].type === DiffRowType.Separator) {
        continue;
      }
      const start: number = Math.max(0, i - context);
      const end: number = Math.min(rows.length - 1, i + context);
      for (let j = start; j <= end; j++) {
        include[j] = true;
      }
    }

    const result: Array<DiffRow> = [];
    let i: number = 0;
    while (i < rows.length) {
      if (include[i]) {
        result.push(rows[i]);
        i += 1;
      } else {
        const start: number = i;
        while (i < rows.length && !include[i]) {
          i += 1;
        }
        const gap: number = i - start;
        if (gap > 0) {
          result.push(DiffRow.separator(`⋯ ${gap} 行未修改 ⋯`));
        }
      }
    }
    return result;
  }

  /**
   * 返回每个连续差异块首行在数组中的下标，用于“上一处/下一处”。
   * 相邻的修改行属于同一块，只跳转一次。
   */
  static changeIndexes(rows: Array<DiffRow>): Array<number> {
    const indexes: Array<number> = [];
    let inChangeBlock: boolean = false;
    for (let i = 0; i < rows.length; i++) {
      const type: DiffRowType = rows[i].type;
      const changed: boolean = type !== DiffRowType.Equal && type !== DiffRowType.Separator;
      if (changed) {
        if (!inChangeBlock) {
          indexes.push(i);
          inChangeBlock = true;
        }
      } else {
        inChangeBlock = false;
      }
    }
    return indexes;
  }

  /**
   * 统一视图中每个连续差异块首行的下标。Removed + Added 视为同一块。
   */
  static unifiedChangeIndexes(rows: Array<UnifiedRow>): Array<number> {
    const indexes: Array<number> = [];
    let inChangeBlock: boolean = false;
    for (let i = 0; i < rows.length; i++) {
      const type: DiffRowType = rows[i].type;
      const changed: boolean = type !== DiffRowType.Equal && type !== DiffRowType.Separator;
      if (changed) {
        if (!inChangeBlock) {
          indexes.push(i);
          inChangeBlock = true;
        }
      } else {
        inChangeBlock = false;
      }
    }
    return indexes;
  }
}
