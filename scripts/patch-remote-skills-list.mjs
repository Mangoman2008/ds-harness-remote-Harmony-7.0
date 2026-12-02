#!/usr/bin/env node
// 让主机 `skills/list` 返回真实技能（本地 monkey patch）
//
// 背景：ds-harness-remote 0.6.8 的远端通道里 `skills/list` 是写死的空实现：
//   case "skills/list":
//     return business(success2({ skills: [] }));
// 所以 DS-Bot 客户端永远看不到技能。本机磁盘上其实有技能：
//   ~/.dsh/skills/vision/SKILL.md、~/.dsh/skills/harmony-sideload/SKILL.md …
//
// 这个脚本只把那一行换成「读目录 → 解析 frontmatter」的实现，不动其它逻辑：
//   - 目录取 $DSH_SKILLS_DIR，缺省 ~/.dsh/skills；目录不存在返回空数组
//   - 每个 */SKILL.md 解析 name/description（缺失 name 用目录名）
//   - 返回 { skills: [{ name, description, path }] }
//
// 用法：
//   node scripts/patch-remote-skills-list.mjs           # 打补丁（幂等）
//   node scripts/patch-remote-skills-list.mjs --check   # 只检查，未打时退出码 1
//
// ⚠️ 每次升级/重装 ds-harness-remote 之后都要重跑一次（新包会覆盖 dist/index.js）。
// 改完需要重启 `dsh web` 才生效；脚本不动进程。首次打补丁会在旁边留
// `index.js.bak-pre-skills`，回滚直接拷回去即可。

import { readFileSync, writeFileSync, existsSync, copyFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { homedir } from 'node:os';
import { join } from 'node:path';

const home = process.env.DSH_HOME || join(homedir(), '.dsh');
const file = join(home, 'profiles/web/node_modules/ds-harness-remote/dist/index.js');
const backup = file + '.bak-pre-skills';
const checkOnly = process.argv.includes('--check');

const ORIGINAL = `        case "skills/list":
          return business(success2({ skills: [] }));`;

const PATCHED = `        case "skills/list": {
          // patched by scripts/patch-remote-skills-list.mjs
          const skillsFs = await import('node:fs');
          const skillsOs = await import('node:os');
          const skillsPath = await import('node:path');
          const skillsDir = process.env.DSH_SKILLS_DIR || skillsPath.join(skillsOs.homedir(), '.dsh', 'skills');
          const skillRows = [];
          try {
            for (const skillEntry of skillsFs.readdirSync(skillsDir, { withFileTypes: true })) {
              if (!skillEntry.isDirectory()) continue;
              const skillFile = skillsPath.join(skillsDir, skillEntry.name, 'SKILL.md');
              let skillText = '';
              try { skillText = skillsFs.readFileSync(skillFile, 'utf8'); } catch { continue; }
              let skillName = skillEntry.name;
              let skillDesc = '';
              const fmMatch = /^---\\r?\\n([\\s\\S]*?)\\r?\\n---/.exec(skillText);
              if (fmMatch) {
                const nameMatch = /^name:\\s*(.+)$/m.exec(fmMatch[1]);
                const descMatch = /^description:\\s*(.+)$/m.exec(fmMatch[1]);
                if (nameMatch) skillName = nameMatch[1].trim();
                if (descMatch) skillDesc = descMatch[1].trim();
              }
              skillRows.push({ name: skillName, description: skillDesc, path: skillFile });
            }
          } catch { /* 目录不存在 → 空数组 */ }
          return business(success2({ skills: skillRows }));
        }`;

if (!existsSync(file)) {
  console.error('✗ 找不到 ' + file + '（没装 ds-harness-remote？）');
  process.exit(2);
}

const source = readFileSync(file, 'utf8');
const patched = source.includes('patched by scripts/patch-remote-skills-list.mjs');
console.log('· 插件：' + file);
console.log('· skills/list 已打补丁：' + patched);

if (checkOnly) {
  if (!patched) {
    console.error('✗ 未打补丁：skills/list 仍返回空数组');
    process.exit(1);
  }
  console.log('✓ 已打补丁');
  process.exit(0);
}

if (patched) {
  console.log('✓ 已经是补丁状态，无需重复执行');
  process.exit(0);
}

if (!source.includes(ORIGINAL)) {
  console.error('✗ 没找到原始的 skills/list 空实现，插件版本可能变了');
  console.error('  期望片段：' + JSON.stringify(ORIGINAL.trim()));
  process.exit(2);
}

if (!existsSync(backup)) {
  copyFileSync(file, backup);
  console.log('· 备份：' + backup);
}

writeFileSync(file, source.replace(ORIGINAL, PATCHED));

// 语法自检：不通过就回滚，别把插件改成加载不了的状态
const check = spawnSync(process.execPath, ['--check', file], { encoding: 'utf8' });
if (check.status !== 0) {
  console.error('✗ 打完补丁后语法自检失败，正在回滚：' + (check.stderr || '').split('\n')[0]);
  if (existsSync(backup)) {
    copyFileSync(backup, file);
    console.error('· 已回滚到 ' + backup);
  }
  process.exit(3);
}

const skillsDir = process.env.DSH_SKILLS_DIR || join(home, 'skills');
console.log('✓ 已把 skills/list 改成读取真实技能（语法自检通过）');
console.log('· 技能目录：' + skillsDir + (existsSync(skillsDir) ? '' : '（当前不存在，会返回空数组）'));
console.log('→ 重启 dsh web 生效（脚本不动进程）');
