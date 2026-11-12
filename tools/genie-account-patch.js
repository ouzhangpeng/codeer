// genie 扩展「账号菜单残留」补丁（IDE 升级会覆盖，升级后重跑本脚本）
//
// 现象：切换账号后，右上角头像菜单里旧账号行不消失，两行一模一样的账号。
// 原因：extensions/genie 的 VscodeAuthenticationProvider 每次切换只 fire
//       {added:[新], removed:[]}，workbench 收不到「移除旧行」事件。
// 做法：把两处 fire 的 removed 改成「旧 sessions 里 id 不同的那些」，并保证
//       fire 发生在 this.sessions 被覆盖之前。
//
// 用法：codeer --patch-genie   （或 node tools/genie-account-patch.js）
// 生效：打完必须重启 CodeBuddy（codeer --relaunch）

const fs = require('fs');

const APP = '/Applications/CodeBuddy CN.app';
const REL = '/Contents/Resources/app/extensions/genie/out/extension/index.js';
const file = APP + REL;
const marker = 'removed:this.sessions.filter';

if (!fs.existsSync(file)) {
  console.error(`❌ 找不到 genie 扩展：${file}`);
  process.exit(1);
}

const src = fs.readFileSync(file, 'utf8');
if (src.includes(marker)) {
  console.log('✅ 补丁已经在了，无需重打');
  process.exit(0);
}

// createSession: `return this.sessions=[X],this._onDidChangeSessions.fire({added:[X],removed:[],changed:[]}),X`
const createRe =
  /return this\.sessions=\[(\w+)\],this\._onDidChangeSessions\.fire\(\{added:\[(\w+)\],removed:\[\],changed:\[\]\}\),(\w+)/g;
// updateSessionsFromStandardAuth: `(this.sessions=[X],this._onDidChangeSessions.fire({added:[X],removed:[],changed:[]}))`
const updateRe =
  /\(this\.sessions=\[(\w+)\],this\._onDidChangeSessions\.fire\(\{added:\[(\w+)\],removed:\[\],changed:\[\]\}\)\)/g;

const count = (re, s) => (s.match(re) || []).length;
const nCreate = count(createRe, src);
const nUpdate = count(updateRe, src);

if (nCreate !== 1 || nUpdate !== 1) {
  console.error(
    `❌ 目标代码位置变了（createSession ${nCreate} 处 / updateSessionsFromStandardAuth ${nUpdate} 处，都应为 1）。`
  );
  console.error('   新版 IDE 可能改写了这段逻辑，需要人工看：');
  console.error(`   ${file}`);
  console.error('   找 `_onDidChangeSessions.fire({added:[...],removed:[],changed:[]})` 出现的位置。');
  process.exit(1);
}

const stamp = new Date().toISOString().slice(0, 10).replace(/-/g, '');
const backup = `${file}.bak-codeer-${stamp}`;
if (!fs.existsSync(backup)) fs.copyFileSync(file, backup);

let out = src.replace(createRe, (_m, a, _b, c) => {
  // 先 fire 再覆盖 sessions，removed 从旧列表算。
  // 关键：session.id 是常量 "CodeBuddy-auth"（所有账号相同），只能按 account.id(uid) 区分
  return `return this._onDidChangeSessions.fire({added:[${a}],removed:this.sessions.filter((s=>s.account&&${c}.account&&s.account.id!==${c}.account.id)),changed:[]}),this.sessions=[${a}],${c}`;
});
out = out.replace(updateRe, (_m, a) => {
  return `(this._onDidChangeSessions.fire({added:[${a}],removed:this.sessions.filter((s=>s.account&&${a}.account&&s.account.id!==${a}.account.id)),changed:[]}),this.sessions=[${a}])`;
});

fs.writeFileSync(file, out);
console.log('✅ 补丁已写入');
console.log(`   备份：${backup}`);
console.log('   重启 IDE 后生效：codeer --relaunch');
