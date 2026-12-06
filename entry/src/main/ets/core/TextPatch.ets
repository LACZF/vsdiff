import { DiffRow, DiffRowType } from '../model/DiffModels';
import { TextDiffEngine } from './TextDiff';

/**
 * 一次按行/按块/按所选范围同步的计划。
 * targetStart 是目标缓冲区行数组的 0 基下标，targetDeleteCount 是需要删除的行数。
 */
export class TextPatchPlan {
  valid: boolean = false;
  error: string = '';
  description: string = '';
  sourceLines: Array<string> = [];
  targetStart: number = 0;
  targetDeleteCount: number = 0;
  targetLineCount: number = 0;
}

/**
 * 只修改内存文本缓冲区的同步结果，不读写文件。
 */
export class TextBufferPatchResult {
  success: boolean = false;
  error: string = '';
  message: string = '';
  leftText: string = '';
  rightText: string = '';
}

/**
 * 文本按行/按差异块/按所选连续范围同步。
 *
 * 同步只修改内存中的左右文本，不会直接写入文件。用户点击“保存”或按 Ctrl+S 时，
 * 才由 DiffView 校验外部修改并写回磁盘。
 */
export class TextPatchEngine {
  static plan(rows: Array<DiffRow>, rowId: number, toRight: boolean, block: boolean,
    endRowId: number = 0): TextPatchPlan {
    const result = new TextPatchPlan();
    let index: number = -1;
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].id === rowId) {
        index = i;
        break;
      }
    }
    if (index < 0) {
      result.error = '未找到对应的差异行，请重新比较。';
      return result;
    }

    const rangeMode: boolean = !block && endRowId > 0;
    let endIndex: number = index;
    if (rangeMode) {
      let foundEnd: boolean = false;
      for (let i = 0; i < rows.length; i++) {
        if (rows[i].id === endRowId) {
          endIndex = i;
          foundEnd = true;
          break;
        }
      }
      if (!foundEnd) {
        result.error = '未找到所选范围的结束行，请重新比较。';
        return result;
      }
      if (endIndex < index) {
        const swap: number = index;
        index = endIndex;
        endIndex = swap;
      }
      let hasChange: boolean = false;
      for (let i = index; i <= endIndex; i++) {
        if (TextPatchEngine.isChanged(rows[i])) {
          hasChange = true;
          break;
        }
      }
      if (!hasChange) {
        result.error = '所选行没有差异。';
        return result;
      }
    } else if (!TextPatchEngine.isChanged(rows[index])) {
      result.error = '相同行不需要同步。';
      return result;
    }

    let start: number = index;
    let end: number = endIndex;
    if (block) {
      while (start > 0 && TextPatchEngine.isChanged(rows[start - 1])) {
        start -= 1;
      }
      while (end + 1 < rows.length && TextPatchEngine.isChanged(rows[end + 1])) {
        end += 1;
      }
    }

    let sourceStartNo: number = -1;
    let sourceEndNo: number = -1;
    for (let i = start; i <= end; i++) {
      const no: number = TextPatchEngine.sourceNo(rows[i], toRight);
      if (no >= 0) {
        result.sourceLines.push(TextPatchEngine.sourceText(rows[i], toRight));
        if (sourceStartNo < 0) {
          sourceStartNo = no;
        }
        sourceEndNo = no;
      }
    }

    let targetLineCount: number = 0;
    for (let i = 0; i < rows.length; i++) {
      const no: number = TextPatchEngine.targetNo(rows[i], toRight);
      if (no > targetLineCount) {
        targetLineCount = no;
      }
    }
    result.targetLineCount = targetLineCount;

    let targetStartNo: number = -1;
    let targetEndNo: number = -1;
    let targetCount: number = 0;
    for (let i = start; i <= end; i++) {
      const no: number = TextPatchEngine.targetNo(rows[i], toRight);
      if (no >= 0) {
        if (targetStartNo < 0) {
          targetStartNo = no;
        }
        targetEndNo = no;
        targetCount += 1;
      }
    }

    if (targetCount > 0) {
      if (targetEndNo - targetStartNo + 1 !== targetCount) {
        result.error = '差异行号不连续，请重新比较。';
        return result;
      }
      result.targetStart = targetStartNo - 1;
      result.targetDeleteCount = targetCount;
    } else {
      // 目标侧在这个差异块中没有任何行：需要确定插入位置。
      let insertAfter: number = -1;
      for (let i = start - 1; i >= 0; i--) {
        const no: number = TextPatchEngine.targetNo(rows[i], toRight);
        if (no >= 0) {
          insertAfter = no;
          break;
        }
      }
      if (insertAfter >= 0) {
        result.targetStart = insertAfter;
      } else {
        let insertBefore: number = -1;
        for (let i = end + 1; i < rows.length; i++) {
          const no: number = TextPatchEngine.targetNo(rows[i], toRight);
          if (no >= 0) {
            insertBefore = no;
            break;
          }
        }
        result.targetStart = insertBefore >= 0 ? insertBefore - 1 : 0;
      }
    }

    if (!block && !rangeMode && result.sourceLines.length === 0) {
      result.error = '该行在源侧不存在，无法按行同步。';
      return result;
    }
    if (result.sourceLines.length === 0 && result.targetDeleteCount === 0) {
      result.error = '没有可同步的内容。';
      return result;
    }

    result.description = TextPatchEngine.describe(result, sourceStartNo, sourceEndNo, toRight);
    result.valid = true;
    return result;
  }

  /**
   * 将同步结果应用到内存文本缓冲区。leftText/rightText 使用 LF 换行。
   */
  static applyToBuffers(leftText: string, rightText: string, rows: Array<DiffRow>, rowId: number,
    toRight: boolean, block: boolean, endRowId: number = 0): TextBufferPatchResult {
    const result = new TextBufferPatchResult();
    const plan: TextPatchPlan = TextPatchEngine.plan(rows, rowId, toRight, block, endRowId);
    if (!plan.valid) {
      result.error = plan.error;
      return result;
    }

    const normalizedLeft: string = TextPatchEngine.normalize(leftText);
    const normalizedRight: string = TextPatchEngine.normalize(rightText);
    const targetText: string = toRight ? normalizedRight : normalizedLeft;
    const targetLines: Array<string> = TextDiffEngine.splitLines(targetText);
    if (plan.targetStart < 0 || plan.targetStart + plan.targetDeleteCount > targetLines.length) {
      result.error = '目标行位置已变化，请重新比较后再同步。';
      return result;
    }

    const nextLines: Array<string> = [];
    for (let i = 0; i < plan.targetStart; i++) {
      nextLines.push(targetLines[i]);
    }
    for (let i = 0; i < plan.sourceLines.length; i++) {
      nextLines.push(plan.sourceLines[i]);
    }
    const copyStart: number = plan.targetStart + plan.targetDeleteCount;
    for (let i = copyStart; i < targetLines.length; i++) {
      nextLines.push(targetLines[i]);
    }

    const trailingNewline: boolean = targetText.endsWith('\n');
    let nextText: string = nextLines.join('\n');
    if (trailingNewline && nextLines.length > 0) {
      nextText += '\n';
    }

    result.leftText = toRight ? normalizedLeft : nextText;
    result.rightText = toRight ? nextText : normalizedRight;
    result.success = true;
    result.message = `${plan.description} 已修改内存内容，保存后才会写回文件。`;
    return result;
  }

  private static normalize(text: string): string {
    if (text.indexOf('\r') < 0) {
      return text;
    }
    return text.split('\r\n').join('\n').split('\r').join('\n');
  }

  private static describe(plan: TextPatchPlan, sourceStartNo: number, sourceEndNo: number,
    toRight: boolean): string {
    const sourceSide: string = toRight ? '左侧' : '右侧';
    const targetSide: string = toRight ? '右侧' : '左侧';
    const sourceRange: string = sourceStartNo === sourceEndNo ?
      `第 ${sourceStartNo} 行` : `第 ${sourceStartNo}–${sourceEndNo} 行`;
    const targetRange: string = plan.targetDeleteCount === 1 ?
      `第 ${plan.targetStart + 1} 行` :
      `第 ${plan.targetStart + 1}–${plan.targetStart + plan.targetDeleteCount} 行`;

    if (plan.sourceLines.length > 0 && plan.targetDeleteCount > 0) {
      if (plan.sourceLines.length === 1 && plan.targetDeleteCount === 1) {
        return `用${sourceSide}${sourceRange}替换${targetSide}${targetRange}。`;
      }
      return `用${sourceSide}${sourceRange}的 ${plan.sourceLines.length} 行` +
        `替换${targetSide}${targetRange}的 ${plan.targetDeleteCount} 行。`;
    }
    if (plan.sourceLines.length > 0) {
      const insertAt: string = plan.targetStart >= plan.targetLineCount ?
        `${targetSide}末尾` : `${targetSide}第 ${plan.targetStart + 1} 行前`;
      if (plan.sourceLines.length === 1) {
        return `在${insertAt}插入${sourceSide}${sourceRange}。`;
      }
      return `在${insertAt}插入${sourceSide}${sourceRange}的 ${plan.sourceLines.length} 行。`;
    }
    if (plan.targetDeleteCount === 1) {
      return `从${targetSide}删除${targetRange}。`;
    }
    return `从${targetSide}删除${targetRange}的 ${plan.targetDeleteCount} 行。`;
  }

  private static isChanged(row: DiffRow): boolean {
    return row.type === DiffRowType.Added || row.type === DiffRowType.Removed ||
      row.type === DiffRowType.Modified;
  }

  private static sourceNo(row: DiffRow, toRight: boolean): number {
    return toRight ? row.leftNo : row.rightNo;
  }

  private static sourceText(row: DiffRow, toRight: boolean): string {
    return toRight ? row.leftText : row.rightText;
  }

  private static targetNo(row: DiffRow, toRight: boolean): number {
    return toRight ? row.rightNo : row.leftNo;
  }
}
