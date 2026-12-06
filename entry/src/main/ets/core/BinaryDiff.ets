import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { BinaryRange } from '../model/DiffModels';

export class BinaryDiffResult {
  ranges: Array<BinaryRange> = [];
  diffBytes: number = 0;
  firstDiff: number = -1;
  rangeCount: number = 0;
  rangeTruncated: boolean = false;
  error: string = '';
}

/**
 * 二进制字节级比较。
 * 直接分块扫描完整文件，内存占用固定；差异区块只用于摘要、跳转和“仅差异”定位，
 * 文件正文由 BinaryRowSource 按可见行从磁盘读取，因此不再受读取窗口限制。
 */
export class BinaryDiffEngine {
  private static readonly MERGE_GAP: number = 16;
  static readonly MAX_RANGES: number = 20000;
  private static readonly SCAN_CHUNK: number = 1024 * 1024;

  /**
   * 逐块比较两个完整文件。offset 始终以文件起点为基准，
   * 一侧提前结束时，缺失字节按不同处理。
   */
  static buildFromFiles(leftRef: string, rightRef: string, leftSize: number,
    rightSize: number): BinaryDiffResult {
    const result = new BinaryDiffResult();
    if (leftRef.length === 0 || rightRef.length === 0) {
      result.error = '缺少文件路径';
      return result;
    }

    let leftFd: number = -1;
    let rightFd: number = -1;
    try {
      if (leftSize > 0) {
        leftFd = fs.openSync(leftRef, fs.OpenMode.READ_ONLY).fd;
      }
      if (rightSize > 0) {
        rightFd = fs.openSync(rightRef, fs.OpenMode.READ_ONLY).fd;
      }

      const length: number = Math.max(leftSize, rightSize);
      if (length === 0) {
        return result;
      }

      const leftBuffer: ArrayBuffer = new ArrayBuffer(BinaryDiffEngine.SCAN_CHUNK);
      const rightBuffer: ArrayBuffer = new ArrayBuffer(BinaryDiffEngine.SCAN_CHUNK);
      let rangeStart: number = -1;
      let rangeEnd: number = -1;
      let base: number = 0;

      while (base < length) {
        const want: number = Math.min(BinaryDiffEngine.SCAN_CHUNK, length - base);
        const leftWant: number = base < leftSize ? Math.min(want, leftSize - base) : 0;
        const rightWant: number = base < rightSize ? Math.min(want, rightSize - base) : 0;
        const leftRead: number = BinaryDiffEngine.readAt(leftFd, leftBuffer, base, leftWant);
        const rightRead: number = BinaryDiffEngine.readAt(rightFd, rightBuffer, base, rightWant);
        if (leftRead < 0 || rightRead < 0) {
          result.error = '读取文件失败，文件可能在比较过程中发生变化。';
          break;
        }
        const chunkLength: number = Math.max(leftRead, rightRead);
        if (chunkLength <= 0) {
          result.error = '读取文件失败，文件可能在比较过程中发生变化。';
          break;
        }

        const leftBytes: Uint8Array = new Uint8Array(leftBuffer, 0, leftRead);
        const rightBytes: Uint8Array = new Uint8Array(rightBuffer, 0, rightRead);
        for (let i = 0; i < chunkLength; i++) {
          const position: number = base + i;
          const leftPresent: boolean = i < leftRead;
          const rightPresent: boolean = i < rightRead;
          const leftByte: number = leftPresent ? leftBytes[i] : -1;
          const rightByte: number = rightPresent ? rightBytes[i] : -1;
          if (leftByte === rightByte) {
            continue;
          }

          result.diffBytes += 1;
          if (result.firstDiff < 0) {
            result.firstDiff = position;
          }
          if (rangeStart < 0) {
            rangeStart = position;
            rangeEnd = position;
          } else if (position - rangeEnd - 1 > BinaryDiffEngine.MERGE_GAP) {
            BinaryDiffEngine.appendRange(result, rangeStart, rangeEnd);
            rangeStart = position;
            rangeEnd = position;
          } else {
            rangeEnd = position;
          }
        }
        base += chunkLength;
      }

      if (rangeStart >= 0) {
        BinaryDiffEngine.appendRange(result, rangeStart, rangeEnd);
      }
    } catch (e) {
      const error = e as BusinessError;
      result.error = error.message.length > 0 ? error.message : '读取文件失败';
    } finally {
      if (leftFd >= 0) {
        try {
          fs.closeSync(leftFd);
        } catch (e) {
          leftFd = -1;
        }
      }
      if (rightFd >= 0) {
        try {
          fs.closeSync(rightFd);
        } catch (e) {
          rightFd = -1;
        }
      }
    }
    return result;
  }

  private static readAt(fd: number, buffer: ArrayBuffer, offset: number, length: number): number {
    if (fd < 0 || length <= 0) {
      return 0;
    }
    try {
      return fs.readSync(fd, buffer, { offset: offset, length: length });
    } catch (e) {
      return -1;
    }
  }

  private static appendRange(result: BinaryDiffResult, start: number, end: number): void {
    result.rangeCount += 1;
    if (result.ranges.length >= BinaryDiffEngine.MAX_RANGES) {
      result.rangeTruncated = true;
      return;
    }
    result.ranges.push(BinaryRange.of(start, end - start + 1));
  }

  static offsetLabel(value: number): string {
    return `0x${BinaryDiffEngine.padHex(value, 8)}`;
  }

  private static padHex(value: number, width: number): string {
    let text: string = value.toString(16).toUpperCase();
    while (text.length < width) {
      text = '0' + text;
    }
    return text;
  }
}
