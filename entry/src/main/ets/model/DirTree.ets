import { DirEntry, EntryStatus } from './DirModels';

/**
 * 目录比较结果里的一行：目录（可折叠）或文件。
 * 目录行携带其所有可见子项的汇总数量，用来在树上直接看出哪个目录有变更。
 */
export class DirTreeRow {
  id: string = '';
  depth: number = 0;
  name: string = '';
  /** 相对路径；目录行不带结尾斜杠。 */
  path: string = '';
  isFolder: boolean = false;
  expanded: boolean = false;
  entry: DirEntry = new DirEntry();

  added: number = 0;
  removed: number = 0;
  modified: number = 0;
  identical: number = 0;
  unknown: number = 0;

  get changed(): number {
    return this.added + this.removed + this.modified;
  }

  get fileCount(): number {
    return this.added + this.removed + this.modified + this.identical + this.unknown;
  }
}

class TreeDir {
  name: string = '';
  path: string = '';
  dirs: Array<TreeDir> = [];
  files: Array<DirEntry> = [];
  added: number = 0;
  removed: number = 0;
  modified: number = 0;
  identical: number = 0;
  unknown: number = 0;
}

/**
 * 把按相对路径对齐的扁平结果整理成目录树行，供列表按层次渲染。
 * 传入的 entries 已按筛选/搜索过滤，目录行的数量也只统计这些可见文件。
 */
export class DirTreeBuilder {
  static build(entries: Array<DirEntry>, collapsed: Array<string>): Array<DirTreeRow> {
    const root: TreeDir = new TreeDir();
    for (let i = 0; i < entries.length; i++) {
      DirTreeBuilder.insert(root, entries[i]);
    }
    DirTreeBuilder.aggregate(root);
    const rows: Array<DirTreeRow> = [];
    DirTreeBuilder.flatten(root, 0, collapsed, rows);
    return rows;
  }

  /** 取相对路径的最后一段，用作文件行的显示名。 */
  static fileName(path: string): string {
    const index: number = path.lastIndexOf('/');
    return index >= 0 ? path.substring(index + 1) : path;
  }

  private static insert(root: TreeDir, entry: DirEntry): void {
    const parts: Array<string> = entry.relativePath.split('/');
    let dir: TreeDir = root;
    for (let i = 0; i < parts.length - 1; i++) {
      const name: string = parts[i];
      if (name.length === 0) {
        continue;
      }
      let found: number = -1;
      for (let k = 0; k < dir.dirs.length; k++) {
        if (dir.dirs[k].name === name) {
          found = k;
          break;
        }
      }
      if (found < 0) {
        const created: TreeDir = new TreeDir();
        created.name = name;
        created.path = dir.path.length === 0 ? name : `${dir.path}/${name}`;
        dir.dirs.push(created);
        dir = created;
      } else {
        dir = dir.dirs[found];
      }
    }
    dir.files.push(entry);
  }

  private static aggregate(dir: TreeDir): void {
    for (let i = 0; i < dir.files.length; i++) {
      DirTreeBuilder.count(dir, dir.files[i].status);
    }
    for (let i = 0; i < dir.dirs.length; i++) {
      const child: TreeDir = dir.dirs[i];
      DirTreeBuilder.aggregate(child);
      dir.added += child.added;
      dir.removed += child.removed;
      dir.modified += child.modified;
      dir.identical += child.identical;
      dir.unknown += child.unknown;
    }
  }

  private static count(dir: TreeDir, status: EntryStatus): void {
    if (status === EntryStatus.Added) {
      dir.added += 1;
    } else if (status === EntryStatus.Removed) {
      dir.removed += 1;
    } else if (status === EntryStatus.Modified) {
      dir.modified += 1;
    } else if (status === EntryStatus.Identical) {
      dir.identical += 1;
    } else {
      dir.unknown += 1;
    }
  }

  private static flatten(dir: TreeDir, depth: number, collapsed: Array<string>,
    rows: Array<DirTreeRow>): void {
    const dirs: Array<TreeDir> = dir.dirs.slice();
    dirs.sort((a: TreeDir, b: TreeDir) => DirTreeBuilder.compareName(a.name, b.name));
    const files: Array<DirEntry> = dir.files.slice();
    files.sort((a: DirEntry, b: DirEntry) => DirTreeBuilder.compareName(
      DirTreeBuilder.fileName(a.relativePath), DirTreeBuilder.fileName(b.relativePath)));

    // 目录排在文件前面，和常见文件管理器一致。
    for (let i = 0; i < dirs.length; i++) {
      const child: TreeDir = dirs[i];
      const folder: DirTreeRow = new DirTreeRow();
      folder.id = `d:${child.path}`;
      folder.depth = depth;
      folder.name = child.name;
      folder.path = child.path;
      folder.isFolder = true;
      folder.expanded = collapsed.indexOf(child.path) < 0;
      folder.added = child.added;
      folder.removed = child.removed;
      folder.modified = child.modified;
      folder.identical = child.identical;
      folder.unknown = child.unknown;
      rows.push(folder);
      if (folder.expanded) {
        DirTreeBuilder.flatten(child, depth + 1, collapsed, rows);
      }
    }
    for (let i = 0; i < files.length; i++) {
      const entry: DirEntry = files[i];
      const file: DirTreeRow = new DirTreeRow();
      file.id = `f:${entry.id}`;
      file.depth = depth;
      file.name = DirTreeBuilder.fileName(entry.relativePath);
      file.path = entry.relativePath;
      file.entry = entry;
      rows.push(file);
    }
  }

  private static compareName(a: string, b: string): number {
    const left: string = a.toLowerCase();
    const right: string = b.toLowerCase();
    if (left < right) {
      return -1;
    }
    return left > right ? 1 : 0;
  }
}
