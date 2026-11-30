#!/usr/bin/env node
// 给已安装的 ds-harness-remote 放行 `stage-file`（本地 monkey patch）
//
// 背景：DS-Bot 客户端发文件走的是主机插件的 `stage-file`（先暂存、再随 send 的
// `files` 一起发）。但远端通道用 `BOT_REMOTE_OPERATIONS` 白名单校验插件端点，
// 0.6.8 里只有 `stage-image`，没有 `stage-file`，于是客户端一调就被判
// `INVALID_MESSAGE`：「The plugin route call is invalid for the remote channel.」
//
// 这个脚本只在白名单数组里插一行，不改任何逻辑：
//   "stage-image",  →  "stage-image",
//                       "stage-file",
//
// 用法：
//   node scripts/patch-remote-stage-file.mjs           # 打补丁（幂等）
//   node scripts/patch-remote-stage-file.mjs --check   # 只检查，未放行时退出码 1
//
// ⚠️ 每次升级/重装 ds-harness-remote 之后都要重跑一次（新包会覆盖 dist/index.js）。
// 改完需要重启 `dsh web` 才生效；脚本不动进程。首次打补丁会在旁边留
// `index.js.bak-pre-stage-file`，回滚直接拷回去即可。

import { readFileSync, writeFileSync, existsSync, copyFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { homedir } from 'node:os';
import { join } from 'node:path';

const home = process.env.DSH_HOME || join(homedir(), '.dsh');
const file = join(home, 'profiles/web/node_modules/ds-harness-remote/dist/index.js');
const checkOnly = process.argv.includes('--check');

if (!existsSync(file)) {
  console.error('✗ 找不到 ' + file + '（没装 ds-harness-remote？）');
  process.exit(2);
}

const source = readFileSync(file, 'utf8');
const arrayStart = source.indexOf('var BOT_REMOTE_OPERATIONS = [');
if (arrayStart < 0) {
  console.error('✗ dist/index.js 里找不到 BOT_REMOTE_OPERATIONS，插件版本可能变了');
  process.exit(2);
}
const arrayEnd = source.indexOf('];', arrayStart);
if (arrayEnd < 0) {
  console.error('✗ BOT_REMOTE_OPERATIONS 数组没有结束符');
  process.exit(2);
}
const arrayText = source.slice(source.indexOf('[', arrayStart), arrayEnd + 1);

// 白名单里有注释，不能直接 JSON.parse：按字符串字面量抽出来即可
const operations = [...arrayText.matchAll(/"([^"\n]+)"/g)].map(match => match[1]);
if (operations.length === 0) {
  console.error('✗ 白名单里没抽到任何端点名');
  process.exit(2);
}

const hasStageFile = operations.includes('stage-file');
const hasStageImage = operations.includes('stage-image');
console.log('· 插件：' + file);
console.log('· 白名单 ' + operations.length + ' 项，stage-image=' + hasStageImage + '，stage-file=' + hasStageFile);

if (hasStageFile) {
  console.log('✓ 已放行 stage-file，无需改动' + (checkOnly ? '' : '（幂等）'));
  process.exit(0);
}
if (checkOnly) {
  console.error('✗ 未放行 stage-file：跑一次 node scripts/patch-remote-stage-file.mjs');
  process.exit(1);
}
if (!hasStageImage) {
  console.error('✗ 白名单里连 stage-image 都没有，拒绝猜位置');
  process.exit(2);
}

// 只在白名单数组内部找插入点，避免误伤别处的同名文本
const anchor = '  "stage-image",';
const idx = arrayText.indexOf(anchor);
if (idx < 0) {
  // 缩进可能不同：退一步按 "stage-image", 找，再补上换行缩进
  const loose = arrayText.indexOf('"stage-image",');
  if (loose < 0) {
    console.error('✗ 找不到 stage-image 那一行，拒绝改动');
    process.exit(2);
  }
}
const abs = arrayStart + source.slice(arrayStart).indexOf('"stage-image",');
const insertAt = abs + '"stage-image",'.length;
const patched = source.slice(0, insertAt) + '\n  "stage-file",' + source.slice(insertAt);

const backup = file + '.bak-pre-stage-file';
if (!existsSync(backup)) {
  copyFileSync(file, backup);
  console.log('· 备份：' + backup);
}
writeFileSync(file, patched);
// 插入后立刻做一次语法自检；不通过就从备份回滚，避免把插件改成加载不了的状态
const check = spawnSync(process.execPath, ['--check', file], { encoding: 'utf8' });
if (check.status !== 0) {
  console.error('✗ 打完补丁后语法自检失败，正在回滚：' + (check.stderr || '').split('\n')[0]);
  if (existsSync(backup)) {
    copyFileSync(backup, file);
    console.error('· 已回滚到 ' + backup);
  }
  process.exit(3);
}
console.log('✓ 已把 stage-file 加进 BOT_REMOTE_OPERATIONS（语法自检通过）');
console.log('→ 重启 dsh web 生效（脚本不动进程）');
