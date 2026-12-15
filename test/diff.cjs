/*
 * Сравнительный тест OrgonDiscountBond v1 (один файл) и v2 (ядро ORC200R + профиль DB).
 * Оба контракта собираются solc 0.8.18 (оптимизатор 200) и разворачиваются в локальной EVM
 * с одинаковыми условиями и отдельными экземплярами стейблкоина. Каждое действие сценария
 * выполняется на обеих версиях; после каждого шага сравниваются результат/причина отказа,
 * возвращаемое значение, события и полный срез состояния.
 *
 * Запуск из корня репозитория: npm install && npm test
 * (или node test/diff.cjs [путь к v1.sol] [папка с ORC200R.sol и OrgonDiscountBond.sol]).
 * По умолчанию v1 — test/reference/OrgonDiscountBond.v1.sol, v2 — contracts/.
 */
'use strict';
const fs = require('fs'), path = require('path');
const solc = require('solc');
const ganache = require('ganache');
const { ethers } = require('ethers');

const [V1 = path.join(__dirname, 'reference', 'OrgonDiscountBond.v1.sol'), V2DIR = path.join(__dirname, '..', 'contracts')] = process.argv.slice(2);
function compile(sources, file, name) {
  const input = { language: 'Solidity', sources, settings: { optimizer: { enabled: true, runs: 200 }, outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object'] } } } };
  const out = JSON.parse(solc.compile(JSON.stringify(input), { import: p => ({ contents: fs.readFileSync(path.join(V2DIR, path.basename(p)), 'utf8') }) }));
  const errs = (out.errors || []).filter(e => e.severity === 'error');
  if (errs.length) throw new Error(errs.map(e => e.formattedMessage).join('\n'));
  const c = out.contracts[file][name];
  return { abi: c.abi, bytecode: '0x' + c.evm.bytecode.object };
}
const A1 = compile({ 'v1/OrgonDiscountBond.sol': { content: fs.readFileSync(V1, 'utf8') } }, 'v1/OrgonDiscountBond.sol', 'OrgonDiscountBond');
const A2 = compile({ 'OrgonDiscountBond.sol': { content: fs.readFileSync(path.join(V2DIR, 'OrgonDiscountBond.sol'), 'utf8') } }, 'OrgonDiscountBond.sol', 'OrgonDiscountBond');
const AS = compile({ 'MockStable.sol': { content: fs.readFileSync(path.join(__dirname, 'MockStable.sol'), 'utf8') } }, 'MockStable.sol', 'MockStable');

const sameAbiPart = (() => {
  const k = x => JSON.stringify(x, Object.keys(x).sort());
  const s1 = new Set(A1.abi.map(x => JSON.stringify(x))), s2 = new Set(A2.abi.map(x => JSON.stringify(x)));
  return { onlyV1: [...s1].filter(x => !s2.has(x)).map(x => JSON.parse(x).name), onlyV2: [...s2].filter(x => !s1.has(x)).map(x => JSON.parse(x).name) };
})();

let fails = 0, checks = 0;
const ok = (cond, msg) => { checks++; if (!cond) { fails++; console.log('  РАСХОЖДЕНИЕ:', msg); } };
const J = v => JSON.stringify(v, (k, x) => typeof x === 'bigint' ? x.toString() : x);

(async () => {
  // Две одинаковые цепочки (по одной на версию): одна мнемоника, одно стартовое время,
  // шаг времени блока фиксирован — одинаковые действия дают одинаковые метки времени.
  const NAMES = ['A', 'R', 'S', 'P', 'I1', 'I2', 'I3', 'X', 'T', 'Z'];
  const makeChain = async () => {
    const provider = new ethers.BrowserProvider(ganache.provider({ logging: { quiet: true },
      chain: { hardfork: 'merge', vmErrorsOnRPCResponse: true, time: new Date('2027-01-01T00:00:00Z') },
      miner: { timestampIncrement: 3, blockGasLimit: 30000000 },
      wallet: { mnemonic: 'test test test test test test test test test test test junk', totalAccounts: 10, defaultBalance: 1000 } }));
    const sg = {}; for (const [i, n] of NAMES.entries()) sg[n] = await provider.getSigner(i);
    return { provider, sg };
  };
  const chains = [await makeChain(), await makeChain()];
  const addr = {}; for (const n of NAMES) addr[n] = await chains[0].sg[n].getAddress();
  for (const n of NAMES) if (await chains[1].sg[n].getAddress() !== addr[n]) throw new Error('цепочки не совпадают');
  const names = Object.fromEntries(Object.entries(addr).map(([n, a]) => [a.toLowerCase(), n]));
  const provider = chains[0].provider;
  const now = async () => (await provider.getBlock('latest')).timestamp;
  const warp = async s => { for (const c of chains) { await c.provider.send('evm_increaseTime', [s]); await c.provider.send('evm_mine', []); } };
  const A = 'A', R = 'R', S = 'S', P = 'P', I1 = 'I1', I2 = 'I2', I3 = 'I3', X = 'X', T = 'T';
  const DAY = 86400;

  const deploy = async (art, args, chain, from = 'A') => { const f = new ethers.ContractFactory(art.abi, art.bytecode, chain.sg[from]); const c = await f.deploy(...args); await c.waitForDeployment(); return c; };
  const reason = e => { const d = e.data || (e.info && e.info.error && e.info.error.data) || (e.error && e.error.data);
    const hex = typeof d === 'string' ? d : d && (d.data || d.result);
    if (typeof hex === 'string' && hex.startsWith('0x08c379a0')) return ethers.AbiCoder.defaultAbiCoder().decode(['string'], '0x' + hex.slice(10))[0];
    if (typeof hex === 'string' && hex.startsWith('0x4e487b71')) return 'panic ' + BigInt('0x' + hex.slice(10));
    return e.reason || e.shortMessage || e.message; };

  // ---------- 1. Проверки конструктора: одинаковые отказы ----------
  console.log('1. Конструктор: отказы при неверных условиях');
  const st0 = await deploy(AS, [], chains[0]); const st0b = await deploy(AS, [], chains[1]);
  if (await st0.getAddress() !== await st0b.getAddress()) throw new Error('адреса стейблкоинов различаются');
  const base = { name: 'Test Bond', symbol: 'TB', paymentToken: await st0.getAddress(), faceValue: 1000_000000n, rateBps: 500n, issueDate: 0n, termDays: 365n, placementDays: 30n, cutoffDaysBeforeMaturity: 7n, maxSupply: 1000n };
  const bad = [
    ['не контракт', { paymentToken: addr.X }], ['нулевой номинал', { faceValue: 0n }], ['нулевой объём', { maxSupply: 0n }],
    ['ставка 0', { rateBps: 0n }], ['ставка 100%', { rateBps: 10000n }], ['нулевой срок', { termDays: 0n }],
    ['размещение 0', { placementDays: 0n }], ['размещение = срок', { placementDays: 365n }], ['закрытие торгов', { cutoffDaysBeforeMaturity: 335n }],
    ['переполнение', { faceValue: (1n << 127n), maxSupply: 4n }], ['ставка и закрытие сразу', { rateBps: 0n, cutoffDaysBeforeMaturity: 400n }]
  ];
  const deployErr = async (art, t, chain) => { try { await deploy(art, [t], chain); return 'OK'; } catch (e) { return reason(e); } };
  for (const [n, d] of bad) {
    const t = { ...base, ...d }; const r1 = await deployErr(A1, t, chains[0]), r2 = await deployErr(A2, t, chains[1]);
    ok(r1 === r2 && r1 !== 'OK', `${n}: v1 "${r1}" / v2 "${r2}"`); console.log(`  ${n}: ${r2}`);
  }

  // ---------- 2. Развёртывание пары ----------
  const issue = BigInt(await now()) + BigInt(DAY);
  const pair = [];
  for (const [i, art] of [A1, A2].entries()) {
    const ch = chains[i];
    const st = await deploy(AS, [], ch), other = await deploy(AS, [], ch);
    const terms = { ...base, paymentToken: await st.getAddress(), issueDate: issue };
    const bond = await deploy(art, [terms], ch);
    const rc = await (await bond.deploymentTransaction()).wait();
    pair.push({ ch, art, bond, st, other, addr: await bond.getAddress(), stAddr: await st.getAddress(), otherAddr: await other.getAddress(), deployLogs: rc.logs, gas: rc.gasUsed });
  }
  const norm = (v, p) => {
    if (typeof v === 'string') { const l = v.toLowerCase(); if (l === p.addr.toLowerCase()) return 'BOND'; if (l === p.stAddr.toLowerCase()) return 'STABLE'; if (l === p.otherAddr.toLowerCase()) return 'OTHER'; return names[l] || v; }
    if (Array.isArray(v)) return v.map(x => norm(x, p));
    if (typeof v === 'bigint') return v.toString();
    return v;
  };
  const stIface = new ethers.Interface(AS.abi);
  const decodeLogs = (logs, p) => logs.map(l => {
    const a = l.address.toLowerCase();
    const iface = a === p.addr.toLowerCase() ? p.bond.interface : stIface;
    const who = a === p.addr.toLowerCase() ? 'BOND' : a === p.stAddr.toLowerCase() ? 'STABLE' : a === p.otherAddr.toLowerCase() ? 'OTHER' : a;
    const ev = iface.parseLog(l); return who + '.' + ev.name + J(norm([...ev.args], p));
  });
  ok(J(decodeLogs(pair[0].deployLogs, pair[0])) === J(decodeLogs(pair[1].deployLogs, pair[1])), 'события развёртывания');
  console.log('2. Развёртывание: газ v1', pair[0].gas.toString(), '· v2', pair[1].gas.toString(), `(+${((Number(pair[1].gas) / Number(pair[0].gas) - 1) * 100).toFixed(1)}%)`);

  // ---------- 3. Срез состояния ----------
  const roles = ['ADMIN_ROLE', 'REGISTRAR_ROLE', 'SETTLEMENT_ROLE', 'PAUSER_ROLE'];
  const who = ['A', 'R', 'S', 'P', 'I1', 'I2', 'I3', 'X', 'T'];
  const viewErr = async f => { try { return await f(); } catch (e) { return 'REVERT:' + reason(e); } };
  async function snapshot(p) {
    const b = p.bond, s = {};
    for (const k of ['name', 'symbol', 'decimals', 'totalSupply', 'isin', 'treasury', 'paused', 'freeTransfersEnabled', 'directSubscriptionEnabled', 'totalRedeemed', 'totalCancelled', 'maxSupply', 'paymentDecimals', 'faceValue', 'rateBps', 'issueDate', 'maturityDate', 'placementEndDate', 'tradingCutoffDate', 'FACE_CURRENCY', 'BPS', 'YEAR', 'currentPrice', 'currentPricePercent', 'redemptionLiability', 'redemptionReserve', 'isFullyFunded', 'isMatured', 'holdersCount'])
      s[k] = norm(await viewErr(() => b[k]()), p);
    s.holders = []; for (let i = 0; i < Number(await b.holdersCount()); i++) s.holders.push(norm(await b.holderAt(i), p));
    s.acc = {};
    for (const n of who) {
      const a = addr[n];
      s.acc[n] = { bal: (await b.balanceOf(a)).toString(), wl: await b.whitelisted(a), fr: await b.frozen(a), stable: (await p.st.balanceOf(a)).toString(),
        roles: (await Promise.all(roles.map(async r => b.hasRole(await b[r](), a)))).map(x => x ? 1 : 0).join('') };
    }
    s.allow = {}; for (const x of ['I1', 'I2', 'I3']) for (const y of ['I2', 'I3', 'S']) s.allow[x + '>' + y] = (await b.allowance(addr[x], addr[y])).toString();
    s.can = {}; for (const [x, y, n] of [['I1', 'I2', 1n], ['I2', 'I1', 1n], ['I1', 'X', 1n], ['I1', 'I1', 1n], ['I1', 'I2', 10n ** 9n], ['I3', 'T', 1n]]) s.can[`${x}>${y}:${n}`] = (await b.canTransfer(addr[x], addr[y], n)).toString();
    const t = BigInt((await p.ch.provider.getBlock('latest')).timestamp);
    s.price = { iss: await viewErr(() => b.priceAt(issue)), t: await viewErr(() => b.priceAt(t)), past: await viewErr(() => b.priceAt(0n)), fut: await viewErr(() => b.priceAt(t + 10n ** 9n)) };
    s.yield = { a: await viewErr(() => b.yieldBps(950_000000n, t)), b: await viewErr(() => b.yieldBps(0n, t)), c: await viewErr(() => b.yieldBps(1001_000000n, t)), d: await viewErr(() => b.yieldBps(950_000000n, t + 10n ** 9n)) };
    s.price = norm(Object.values(s.price), p); s.yield = norm(Object.values(s.yield), p);
    s.stable = { bond: (await p.st.balanceOf(p.addr)).toString() };
    return s;
  }

  // ---------- 4. Сценарий ----------
  let step = 0;
  async function act(label, signer, fn, args = [], { allowRevert = true } = {}) {
    step++;
    const res = [];
    for (const p of pair) {
      const c = p.bond.connect(p.ch.sg[signer]);
      const a = typeof args === 'function' ? await args(p) : args;
      let ret, status, logs = [];
      try { ret = norm(await c[fn].staticCall(...a), p); } catch (e) { ret = 'REVERT:' + reason(e); }
      try { const tx = await c[fn](...a, { gasLimit: 5000000 }); const rc = await tx.wait(); status = 'ok'; logs = decodeLogs(rc.logs, p); }
      catch (e) { status = 'REVERT:' + reason(e); if (/coalesce/.test(status) && /^"REVERT:/.test(J(ret))) status = JSON.parse(J(ret)); }
      res.push({ ret: J(ret), status, logs: J(logs), snap: J(await snapshot(p)) });
    }
    const [r1, r2] = res;
    ok(r1.status === r2.status, `${step}. ${label}: статус v1 ${r1.status} / v2 ${r2.status}`);
    ok(r1.ret === r2.ret, `${step}. ${label}: результат v1 ${r1.ret} / v2 ${r2.ret}`);
    ok(r1.logs === r2.logs, `${step}. ${label}: события\n    v1 ${r1.logs}\n    v2 ${r2.logs}`);
    ok(r1.snap === r2.snap, `${step}. ${label}: состояние`);
    if (r1.snap !== r2.snap) { const a = JSON.parse(r1.snap), b = JSON.parse(r2.snap); for (const k of Object.keys(a)) if (J(a[k]) !== J(b[k])) console.log('    ', k, J(a[k]), '≠', J(b[k])); }
    console.log(`  ${String(step).padStart(2)}. ${label}: ${r2.status === 'ok' ? 'выполнено' : r2.status}`);
    return r2;
  }
  const stableDo = async (signer, fn, args) => { for (const p of pair) await (await p.st.connect(p.ch.sg[signer])[fn](...(typeof args === 'function' ? await args(p) : args))).wait(); };
  const role = async (r) => pair[0].bond[r]();
  const R_REG = await role('REGISTRAR_ROLE'), R_SET = await role('SETTLEMENT_ROLE'), R_PAU = await role('PAUSER_ROLE'), R_ADM = await role('ADMIN_ROLE');
  const ref = ethers.encodeBytes32String('KASE-0001'), why = ethers.encodeBytes32String('court');

  console.log('3. Сценарий обращения');
  await act('placeTo до начала размещения', A, 'placeTo', [addr.I1, 1n]);
  await act('выдать роль регистратора', A, 'grantRole', [R_REG, addr.R]);
  await act('выдать роль расчётного агента', A, 'grantRole', [R_SET, addr.S]);
  await act('выдать роль паузы', A, 'grantRole', [R_PAU, addr.P]);
  await act('выдать роль нулевому адресу', A, 'grantRole', [R_PAU, ethers.ZeroAddress]);
  await act('выдать роль без прав', X, 'grantRole', [R_ADM, addr.X]);
  await act('белый список', R, 'setWhitelisted', [[addr.I1, addr.I2, addr.I3, addr.T], true]);
  await act('белый список с нулевым адресом', R, 'setWhitelisted', [[addr.I1, ethers.ZeroAddress], true]);
  await act('ISIN неверной длины', A, 'setIsin', ['KZ123']);
  await act('ISIN', A, 'setIsin', ['KZ2C00012345']);
  await act('ISIN повторно', A, 'setIsin', ['KZ2C00099999']);
  await act('казначейство = 0', A, 'setTreasury', [ethers.ZeroAddress]);
  await act('казначейство', A, 'setTreasury', [addr.T]);
  await act('подписка выключена', I3, 'subscribe', [1n]);
  await warp(DAY + 10);
  await act('placeTo', R, 'placeTo', [addr.I1, 100n]);
  await act('placeTo не в белом списке', R, 'placeTo', [addr.X, 1n]);
  await act('placeTo 0', R, 'placeTo', [addr.I1, 0n]);
  await act('placeTo сверх объёма', R, 'placeTo', [addr.I1, 901n]);
  await act('placeTo без роли', X, 'placeTo', [addr.I1, 1n]);
  await stableDo(A, 'mint', [addr.I2, 1_000_000_000000n]);
  await stableDo(I2, 'approve', p => [p.addr, 10n ** 30n]);
  await act('placeDvP выше номинала', S, 'placeDvP', [addr.I2, 10n, 10_001_000000n]);
  await act('placeDvP', S, 'placeDvP', [addr.I2, 50n, 47_619_000000n]);
  await act('включить подписку', A, 'setDirectSubscription', [true]);
  await stableDo(A, 'mint', [addr.I3, 100_000_000000n]);
  await act('подписка без approve', I3, 'subscribe', [10n]);
  await stableDo(I3, 'approve', p => [p.addr, 10n ** 30n]);
  await act('подписка', I3, 'subscribe', [10n]);
  await act('перевод I1→I2', I1, 'transfer', [addr.I2, 5n]);
  await act('перевод не в белый список', I1, 'transfer', [addr.X, 1n]);
  await act('перевод самому себе', I1, 'transfer', [addr.I1, 1n]);
  await act('перевод 0', I1, 'transfer', [addr.I2, 0n]);
  await act('перевод больше баланса', I1, 'transfer', [addr.I2, 1000n]);
  await act('перевод на адрес контракта', I1, 'transfer', p => [p.addr, 1n]);
  await act('approve I1→I3', I1, 'approve', [addr.I3, 3n]);
  await act('transferFrom', I3, 'transferFrom', [addr.I1, addr.I2, 2n]);
  await act('transferFrom сверх разрешения', I3, 'transferFrom', [addr.I1, addr.I2, 2n]);
  await act('арест I3', R, 'setFrozen', [addr.I3, true]);
  await act('transferFrom арестованным', I3, 'transferFrom', [addr.I1, addr.I2, 1n]);
  await act('снять арест I3', R, 'setFrozen', [addr.I3, false]);
  await act('approve без ограничения', I1, 'approve', [addr.I3, ethers.MaxUint256]);
  await act('transferFrom без ограничения', I3, 'transferFrom', [addr.I1, addr.I2, 1n]);
  await act('только через биржу', A, 'setFreeTransfers', [false]);
  await act('перевод при закрытых переводах', I1, 'transfer', [addr.I2, 1n]);
  await act('settleFOP', S, 'settleFOP', [addr.I1, addr.I2, 1n, ref]);
  await stableDo(A, 'mint', [addr.I1, 10_000_000000n]);
  await stableDo(I1, 'approve', p => [p.addr, 10n ** 30n]);
  await act('settleDvP', S, 'settleDvP', [addr.I2, addr.I1, 2n, 1_900_000000n, ref]);
  await act('settleDvP без роли', I1, 'settleDvP', [addr.I2, addr.I1, 2n, 1n, ref]);
  await act('settleDvP самому себе', S, 'settleDvP', [addr.I2, addr.I2, 1n, 1n, ref]);
  await act('открыть переводы', A, 'setFreeTransfers', [true]);
  await act('пауза', P, 'pause', []);
  await act('перевод на паузе', I1, 'transfer', [addr.I2, 1n]);
  await act('placeTo на паузе', R, 'placeTo', [addr.I1, 1n]);
  await act('снять паузу без прав', P, 'unpause', []);
  await act('снять паузу', A, 'unpause', []);
  await act('арест I2', R, 'setFrozen', [addr.I2, true]);
  await act('принудительный перевод не в белый список', R, 'forcedTransfer', [addr.I2, addr.X, 1n, why]);
  await act('принудительный перевод арестованного', R, 'forcedTransfer', [addr.I2, addr.I1, 4n, why]);
  await act('отозвать свою роль админа', A, 'revokeRole', [R_ADM, addr.A]);
  await act('отозвать роль паузы', A, 'revokeRole', [R_PAU, addr.P]);
  await act('пауза без роли', P, 'pause', []);
  await act('rescueToken стейблкоина', A, 'rescueToken', p => [p.stAddr, addr.A, 1n]);
  await act('rescueToken облигаций', A, 'rescueToken', p => [p.addr, addr.A, 1n]);
  for (const p of pair) await (await p.other.mint(p.addr, 500n)).wait();
  await act('rescueToken постороннего токена', A, 'rescueToken', p => [p.otherAddr, addr.X, 300n]);
  await act('перевод I1→казначейство', I1, 'transfer', [addr.T, 3n]);
  await act('аннулировать сверх баланса', A, 'cancelTreasuryBonds', [4n]);
  await act('аннулировать', A, 'cancelTreasuryBonds', [2n]);
  await act('аннулировать без роли', T, 'cancelTreasuryBonds', [1n]);
  // предел объёма учитывает аннулированные бумаги: остаток = maxSupply − в обращении − аннулировано
  const left = async () => { const b = pair[0].bond; return (await b.maxSupply()) - (await b.totalSupply()) - (await b.totalCancelled()); };
  const L1 = await left();
  await act('placeTo остаток + 1', R, 'placeTo', [addr.I1, L1 + 1n]);
  await act('placeTo ровно остаток', R, 'placeTo', [addr.I1, L1]);
  await act('placeTo сверх выпуска', R, 'placeTo', [addr.I1, 1n]);
  await act('перевод I1→I3 крупный', I1, 'transfer', [addr.I3, 800n]);
  await warp(30 * DAY);
  await act('placeTo после размещения', R, 'placeTo', [addr.I1, 1n]);
  await act('подписка после размещения', I3, 'subscribe', [1n]);
  await act('перевод в обращении', I3, 'transfer', [addr.I1, 4n]);
  await warp(330 * DAY);
  await act('перевод после закрытия торгов', I1, 'transfer', [addr.I3, 1n]);
  await act('settleFOP после закрытия торгов', S, 'settleFOP', [addr.I1, addr.I3, 1n, ref]);
  await act('принудительный перевод после закрытия', R, 'forcedTransfer', [addr.I1, addr.I3, 1n, why]);
  await act('погашение до срока', I1, 'redeem', []);
  await warp(8 * DAY);
  await act('погашение без резерва', I1, 'redeem', []);
  await stableDo(A, 'mint', [addr.A, 10_000_000_000000n]);
  await stableDo(A, 'approve', p => [p.addr, 10n ** 30n]);
  await act('внести на погашение частично', A, 'fundRedemption', [10_000_000000n]);
  await act('вывести излишек (нет)', A, 'withdrawExcess', [addr.A]);
  await act('внести на погашение', A, 'fundRedemption', [200_000_000000n]);
  await act('погашение I1', I1, 'redeem', []);
  await act('погашение I1 повторно', I1, 'redeem', []);
  await act('погашение арестованного', I2, 'redeem', []);
  await act('пакетное погашение', R, 'redeemBatch', [[addr.I2, addr.I3, addr.X, addr.T]]);
  await act('погашение ареста на 0', R, 'redeemFrozenTo', [addr.I2, ethers.ZeroAddress, why]);
  await act('погашение не арестованного', R, 'redeemFrozenTo', [addr.I3, addr.X, why]);
  await act('погашение ареста по решению суда', R, 'redeemFrozenTo', [addr.I2, addr.X, why]);
  await act('вывести излишек на 0', A, 'withdrawExcess', [ethers.ZeroAddress]);
  await act('вывести излишек', A, 'withdrawExcess', [addr.A]);
  await act('подписка после погашения', I3, 'subscribe', [1n]);

  // ---------- 5. Только v2: обнаружение типа ----------
  console.log('4. Обнаружение типа (v2)');
  const b2 = pair[1].bond;
  const sel = s => ethers.id(s).slice(0, 10);
  const xor = list => '0x' + list.reduce((a, s) => a ^ BigInt(sel(s)), 0n).toString(16).padStart(8, '0');
  const f2 = A2.abi.filter(x => x.type === 'function').map(x => `${x.name}(${x.inputs.map(i => i.type === 'tuple' ? '(' + i.components.map(c => c.type).join(',') + ')' : i.type).join(',')})`);
  const orc20 = ['totalSupply()', 'balanceOf(address)', 'transfer(address,uint256)', 'transferFrom(address,address,uint256)', 'approve(address,uint256)', 'allowance(address,address)'];
  const core = ['hasRole(bytes32,address)', 'grantRole(bytes32,address)', 'revokeRole(bytes32,address)', 'whitelisted(address)', 'frozen(address)', 'setWhitelisted(address[],bool)', 'setFrozen(address,bool)', 'canTransfer(address,address,uint256)', 'forcedTransfer(address,address,uint256,bytes32)', 'paused()', 'pause()', 'unpause()', 'freeTransfersEnabled()', 'setFreeTransfers(bool)', 'settleDvP(address,address,uint256,uint256,bytes32)', 'settleFOP(address,address,uint256,bytes32)', 'placeTo(address,uint256)', 'placeDvP(address,uint256,uint256)', 'holdersCount()', 'holderAt(uint256)', 'isin()', 'setIsin(string)', 'treasury()', 'setTreasury(address)', 'paymentToken()', 'paymentDecimals()', 'maxSupply()', 'rescueToken(address,address,uint256)'];
  const db = ['faceValue()', 'rateBps()', 'issueDate()', 'placementEndDate()', 'tradingCutoffDate()', 'maturityDate()', 'priceAt(uint256)', 'currentPrice()', 'currentPricePercent()', 'yieldBps(uint256,uint256)', 'subscribe(uint256)', 'directSubscriptionEnabled()', 'setDirectSubscription(bool)', 'fundRedemption(uint256)', 'redeem()', 'redeemBatch(address[])', 'redeemFrozenTo(address,address,bytes32)', 'withdrawExcess(address)', 'redemptionLiability()', 'redemptionReserve()', 'isFullyFunded()', 'isMatured()', 'cancelTreasuryBonds(uint256)', 'totalRedeemed()', 'totalCancelled()'];
  for (const s of [...orc20, ...core, ...db]) ok(f2.includes(s), 'в ABI v2 нет ' + s);
  const ids = { 'ERC-165': xor(['supportsInterface(bytes4)']), 'oRC-20': xor(orc20), 'ядро oRC-200R': xor(core), 'oRC-200R-DB': xor(db) };
  ok(J(ids) === J({ 'ERC-165': '0x01ffc9a7', 'oRC-20': '0x36372b07', 'ядро oRC-200R': '0x2a2e6d37', 'oRC-200R-DB': '0xb4322d52' }), 'идентификаторы не совпадают со спецификацией: ' + J(ids));
  for (const [n, id] of Object.entries(ids)) { const r = await b2.supportsInterface(id); ok(r === true, n + ' не поддержан'); console.log(`  supportsInterface ${id} (${n}): ${r}`); }
  for (const id of ['0xffffffff', '0x00000000', '0x12345678', '0xd9b67a26']) { const r = await b2.supportsInterface(id); ok(r === false, id + ' не должен поддерживаться'); }
  ok(await b2.standard() === 'oRC-200R-DB/1', 'standard()');
  console.log('  standard():', await b2.standard());
  ok(J(sameAbiPart.onlyV1) === '[]' && J(sameAbiPart.onlyV2.sort()) === J(['standard', 'supportsInterface']), 'ABI: ' + J(sameAbiPart));
  console.log('  ABI: в v2 добавлены', sameAbiPart.onlyV2.join(', '), '; из v1 ничего не убрано');

  console.log(`\nПроверок: ${checks}, расхождений: ${fails}`);
  process.exit(fails ? 1 : 0);
})().catch(e => { console.error(e); process.exit(2); });
