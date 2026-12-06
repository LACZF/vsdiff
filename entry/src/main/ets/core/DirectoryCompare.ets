import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs, ListFileOptions } from '@kit.CoreFileKit';
import { DirCompareResult, DirEntry, EntryStatus, ScanResult } from '../model/DirModels';
import { FileService, delay } from './FileService';
import { Format } from '../common/Format';

/**
 * 递归扫描文件夹，返回相对于根目录的文件路径。
 */
export class DirectoryScanner {
  static async scan(ref: string, maxFiles: number): Promise<ScanResult> {
    const rootPath: string = FileService.uriToPath(ref);
    if (rootPath.length === 0) {
      return ScanResult.of([], '', false, '文件夹路径为空');
    }

    let names: Array<string> = [];
    let accessRoot: string = rootPath;
    try {
      const options: ListFileOptions = {
        recursion: true,
        listNum: maxFiles + 1
      };
      names = await fs.listFile(rootPath, options);
    } catch (e) {
      try {
        const options: ListFileOptions = {
          recursion: true,
          listNum: maxFiles + 1
        };
        // 部分设备只允许通过 Picker 返回的 URI 访问用户目录，
        // 路径方式失败时回退到 URI 方式，并让后续读取也使用 URI。
        accessRoot = ref;
        names = await fs.listFile(ref, options);
      } catch (secondError) {
        const error = secondError as BusinessError;
        return ScanResult.of([], rootPath, false,
          `无法读取文件夹：${error.message.length > 0 ? error.message : '权限不足或路径不可访问'}`);
      }
    }

    const files: Array<string> = [];
    let truncated: boolean = false;
    for (let i = 0; i < names.length; i++) {
      if (files.length >= maxFiles) {
        truncated = true;
        break;
      }
      let relative: string = names[i];
      if (relative.startsWith('/')) {
        relative = relative.substring(1);
      }
      if (relative.length === 0) {
        continue;
      }
      const fullPath: string = Format.joinPath(accessRoot, relative);
      try {
        const stat = fs.statSync(fullPath);
        if (!stat.isDirectory()) {
          files.push(relative);
        }
      } catch (e) {
        // 单个文件无法访问时跳过，不影响整个目录。
      }
      if (i % 200 === 199) {
        await delay(0);
      }
    }
    files.sort((a: string, b: string) => a.toLowerCase() < b.toLowerCase() ? -1 :
      (a.toLowerCase() > b.toLowerCase() ? 1 : 0));
    return ScanResult.of(files, accessRoot, truncated, '');
  }
}

/**
 * 目录比较：先比较文件大小，大小相同时逐字节比较内容。
 */
export class DirectoryCompareEngine {
  static readonly MAX_FILES_PER_SIDE: number = 4000;
  static readonly MAX_COMPARE_BYTES: number = 512 * 1024 * 1024;

  static async compare(leftRef: string, rightRef: string, leftName: string,
    rightName: string): Promise<DirCompareResult> {
    const result = new DirCompareResult();
    result.leftRoot = leftName;
    result.rightRoot = rightName;

    const leftScan: ScanResult = await DirectoryScanner.scan(leftRef, DirectoryCompareEngine.MAX_FILES_PER_SIDE);
    const rightScan: ScanResult = await DirectoryScanner.scan(rightRef, DirectoryCompareEngine.MAX_FILES_PER_SIDE);

    if (leftScan.error.length > 0 || rightScan.error.length > 0) {
      result.error = leftScan.error.length > 0 ? leftScan.error : rightScan.error;
      return result;
    }
    result.leftRootPath = leftScan.rootPath;
    result.rightRootPath = rightScan.rootPath;

    const warnings: Array<string> = [];
    if (leftScan.truncated || rightScan.truncated) {
      warnings.push(`文件数量超过 ${DirectoryCompareEngine.MAX_FILES_PER_SIDE} 个，仅比较了部分文件。`);
    }

    const entries: Array<DirEntry> = [];
    let i: number = 0;
    let j: number = 0;
    let comparedBytes: number = 0;
    let overBudget: boolean = false;

    while (i < leftScan.files.length || j < rightScan.files.length) {
      let relative: string = '';
      let hasLeft: boolean = false;
      let hasRight: boolean = false;
      if (i < leftScan.files.length && j < rightScan.files.length) {
        const leftNameValue: string = leftScan.files[i];
        const rightNameValue: string = rightScan.files[j];
        if (leftNameValue === rightNameValue) {
          relative = leftNameValue;
          hasLeft = true;
          hasRight = true;
          i += 1;
          j += 1;
        } else if (leftNameValue.toLowerCase() <= rightNameValue.toLowerCase()) {
          relative = leftNameValue;
          hasLeft = true;
          i += 1;
        } else {
          relative = rightNameValue;
          hasRight = true;
          j += 1;
        }
      } else if (i < leftScan.files.length) {
        relative = leftScan.files[i];
        hasLeft = true;
        i += 1;
      } else {
        relative = rightScan.files[j];
        hasRight = true;
        j += 1;
      }

      const leftPath: string = hasLeft ? Format.joinPath(leftScan.rootPath, relative) : '';
      const rightPath: string = hasRight ? Format.joinPath(rightScan.rootPath, relative) : '';
      const leftSize: number = hasLeft ? FileService.statSize(leftPath) : -1;
      const rightSize: number = hasRight ? FileService.statSize(rightPath) : -1;

      if (hasLeft && !hasRight) {
        entries.push(DirEntry.of(relative, EntryStatus.Removed, leftPath, '', leftSize, -1,
          Format.size(leftSize)));
      } else if (!hasLeft && hasRight) {
        entries.push(DirEntry.of(relative, EntryStatus.Added, '', rightPath, -1, rightSize,
          Format.size(rightSize)));
      } else if (leftSize < 0 || rightSize < 0) {
        entries.push(DirEntry.of(relative, EntryStatus.Unknown, leftPath, rightPath,
          leftSize, rightSize, '无法读取文件信息'));
      } else if (leftSize !== rightSize) {
        entries.push(DirEntry.of(relative, EntryStatus.Modified, leftPath, rightPath,
          leftSize, rightSize, `${Format.size(leftSize)} → ${Format.size(rightSize)}`));
      } else if (leftSize === 0) {
        entries.push(DirEntry.of(relative, EntryStatus.Identical, leftPath, rightPath,
          leftSize, rightSize, '空文件'));
      } else if (overBudget) {
        entries.push(DirEntry.of(relative, EntryStatus.Unknown, leftPath, rightPath,
          leftSize, rightSize, '未比较（超出扫描预算）'));
      } else {
        const equal: boolean = FileService.filesEqual(leftPath, rightPath);
        comparedBytes += leftSize;
        if (comparedBytes > DirectoryCompareEngine.MAX_COMPARE_BYTES) {
          overBudget = true;
        }
        entries.push(DirEntry.of(relative, equal ? EntryStatus.Identical : EntryStatus.Modified,
          leftPath, rightPath, leftSize, rightSize, equal ? Format.size(leftSize) : '内容不同'));
      }

      if (entries.length % 50 === 0) {
        await delay(0);
      }
    }

    if (overBudget) {
      warnings.push('已比较的内容超过 512 MB，剩余相同大小的文件标记为“未比较”。');
    }

    result.entries = entries;
    for (let index = 0; index < entries.length; index++) {
      const status: EntryStatus = entries[index].status;
      if (status === EntryStatus.Added) {
        result.added += 1;
      } else if (status === EntryStatus.Removed) {
        result.removed += 1;
      } else if (status === EntryStatus.Modified) {
        result.modified += 1;
      } else if (status === EntryStatus.Identical) {
        result.identical += 1;
      } else {
        result.unknown += 1;
      }
    }
    result.warning = warnings.join('\n');
    return result;
  }
}
