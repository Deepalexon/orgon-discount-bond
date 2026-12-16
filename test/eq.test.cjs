/*
 * Тест OrgonShare (oRC-200R-EQ) в локальной EVM.
 * Контракт собирается solc 0.8.18 (оптимизатор 200). Сценарий со сдвигом времени: размещение в пределах
 * объявленных акций, переводы, снимки реестра на любую дату, два дивиденда (фиксация, внесение, выплата
 * держателем, пакетом и по аресту), выкуп и аннулирование, пауза, вывод излишка.
 * Снимки и дивиденды сверяются с независимой моделью по событиям Transfer: баланс на момент t —
 * баланс после последнего блока с временем < t.
 *
 * Запуск из корня репозитория: npm run test:eq
 */
'use strict';
const fs = require('fs'), path = require('path');
const solc = require('solc');
const ganache = require('ganache');
const { ethers } = require('ethers');

const DIR = path.join(__dirname, '..', 'contracts');
function compile() {
  const sources = {};
  for (const f of ['ORC200R.sol', 'OrgonShare.sol']) sources['contracts/' + f] = { content: fs.readFileSync(path.join(DIR, f), 'utf8') };
  sources['test/MockStable.sol'] = { content: fs.readFileSync(path.join(__dirname, 'MockStable.sol'), 'utf8') };
  const out = JSON.parse(solc.compile(JSON.stringify({ language: 'Solidity', sources, settings: { optimizer: { enabled: true, runs: 200 }, outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object', 'evm.deployedBytecode.object'] } } } })));
  const errs = (out.errors || []).filter(e => e.severity === 'error');
  if (errs.length) throw new Error(errs.map(e => e.formattedMessage).join('\n'));
  return { eq: out.contracts['contracts/OrgonShare.sol'].OrgonShare, core: out.contracts['contracts/ORC200R.sol'].ORC200R, st: out.contracts['test/MockStable.sol'].MockStable };
}

let checks = 0, fails = 0;
const ok = (c, m) => { checks++; if (!c) { fails++; console.log('  ОШИБКА:', m); } };
const eq = (a, b, m) => ok(a === b || (typeof a === 'bigint' && a === BigInt(b)), `${m}: получено ${a}, ожидалось ${b}`);
const coder = ethers.AbiCoder.defaultAbiCoder();
function decode(e) {
  const d = e.data || (e.info && e.info.error && e.info.error.data) || (e.error && e.error.data);
  const hex = typeof d === 'string' ? d : d && (d.data || d.result);
  if (typeof hex === 'string' && hex.startsWith('0x08c379a0')) return coder.decode(['string'], '0x' + hex.slice(10))[0];
  return 'REVERT:' + (e.reason || e.shortMessage || e.message);
}

(async () => {
  console.log('solc', solc.version());
  const { eq: C, core, st } = compile();
  console.log('OrgonShare: код развёртывания', C.evm.bytecode.object.length / 2, 'байт, код контракта', C.evm.deployedBytecode.object.length / 2, 'байт');

  const T0 = Date.UTC(2027, 0, 1) / 1000;
  const provider = new ethers.BrowserProvider(ganache.provider({ logging: { quiet: true }, wallet: { mnemonic: 'test test test test test test test test test test test junk' },
    chain: { vmErrorsOnRPCResponse: true, time: new Date(T0 * 1000) }, miner: { timestampIncrement: 2, blockGasLimit: 30000000 } }));
  const S = await Promise.all([0, 1, 2, 3, 4, 5].map(i => provider.getSigner(i)));
  const [ADM, A, B, Cc, X, OUT] = S;
  const [adm, a, b, c, x, out] = await Promise.all(S.map(s => s.getAddress()));
  const NAME = { [adm]: 'казначейство', [a]: 'A', [b]: 'B', [c]: 'C', [x]: 'X', [out]: 'OUT' };
  const ACC = [adm, a, b, c, x, out];
  const now = async () => BigInt((await provider.send('eth_getBlockByNumber', ['latest', false])).timestamp);
  const warpTo = async t => { const n = await now(); if (t > n) { await provider.send('evm_increaseTime', [Number(t - n)]); await provider.send('evm_mine', []); } };

  const usd = await new ethers.ContractFactory(st.abi, '0x' + st.evm.bytecode.object, ADM).deploy().then(k => k.waitForDeployment());
  const U = v => BigInt(Math.round(v * 1e6));
  for (const s of [ADM, A, B, Cc, X]) await (await usd.mint(await s.getAddress(), U(1e6))).wait();

  const F = new ethers.ContractFactory(C.abi, '0x' + C.evm.bytecode.object, ADM);
  const ctorWhy = async t => { const tx = await F.getDeployTransaction(t); try { await provider.call({ ...tx, from: adm }); return null; } catch (e) { return decode(e); } };
  eq(await ctorWhy(['XYZ', 'XYZ', x, 1000n]), 'Share: payment token is not a contract', 'стейблкоин не контракт');
  eq(await ctorWhy(['XYZ', 'XYZ', usd.target, 0n]), 'Share: bad authorized shares', 'ноль объявленных акций');
  eq(await ctorWhy(['XYZ', 'XYZ', usd.target, 2n ** 128n]), 'Share: bad authorized shares', 'слишком много акций');

  const share = await F.deploy(['XYZ JSC common shares', 'XYZ', usd.target, 1000n]).then(k => k.waitForDeployment());
  console.log('Газ развёртывания в EVM:', (await share.deploymentTransaction().wait()).gasUsed.toString());
  const iface = share.interface;
  const as = s => share.connect(s);
  const why = async (s, fn, ...args) => { try { await as(s)[fn].staticCall(...args); return null; } catch (e) { return decode(e); } };

  // ---------- модель ----------
  const hist = {};                                   // адрес -> [[время, баланс после]]
  const paidModel = {};                              // id -> адрес -> сумма
  const send = async (s, fn, ...args) => {
    const r = await (await as(s)[fn](...args, { gasLimit: 5_000_000 })).wait();   // оценка газа в другом блоке занижает запись снимка
    const ts = BigInt((await provider.getBlock(r.blockNumber)).timestamp);
    const events = r.logs.filter(l => l.address === share.target).map(l => iface.parseLog(l));
    for (const ev of events) {
      if (ev.name === 'Transfer') for (const [who, d] of [[ev.args.from, -ev.args.value], [ev.args.to, ev.args.value]]) {
        if (who === ethers.ZeroAddress) continue;
        const h = hist[who] || (hist[who] = [[0n, 0n]]);
        h.push([ts, h[h.length - 1][1] + d]);
      }
      if (ev.name === 'DividendPaid') { const m = paidModel[ev.args.id] || (paidModel[ev.args.id] = {}); m[ev.args.holder] = (m[ev.args.holder] || 0n) + ev.args.amount; }
    }
    return { r, ts, events };
  };
  const balAt = (who, t) => { let v = 0n; for (const [ts, bal] of (hist[who] || [])) if (ts < t) v = bal; return v; };
  const verifySnap = async (label, times) => {
    for (const t of times) for (const w of ACC) eq(await share.balanceOfAt(w, t), balAt(w, t), `${label}: balanceOfAt ${NAME[w]} на ${t - BigInt(T0)}`);
  };
  const divs = [];                                   // {perShare, record, pay, treasury}
  const verifyDiv = async (label, id) => {
    const d = divs[id], t = await now();
    const info = await share.dividendInfo(id);
    if (t + 2n < d.record) { eq(info.eligibleShares, 0n, `${label}: до фиксации участвующих акций нет`); return; }
    let eligible = 0n;
    for (const w of ACC) if (w !== d.treasury) eligible += balAt(w, d.record);
    eq(info.eligibleShares, eligible, `${label}: участвующие акции дивиденда ${id}`);
    eq(info.totalAmount, eligible * d.perShare, `${label}: сумма дивиденда ${id}`);
    let dueSum = 0n;
    for (const w of ACC) {
      const want = w === d.treasury || (paidModel[id] && paidModel[id][w]) ? 0n : balAt(w, d.record) * d.perShare;
      const got = await share.dividendDue(id, w);
      eq(got, want, `${label}: причитается ${NAME[w]} по дивиденду ${id}`);
      dueSum += got;
    }
    eq(dueSum + info.paid, info.totalAmount, `${label}: причитается + выплачено = сумма дивиденда ${id}`);
  };

  // ---------- стандарт ----------
  eq(await share.standard(), 'oRC-200R-EQ/1', 'standard()');
  for (const [id, want] of [['0x01ffc9a7', true], ['0x36372b07', true], ['0x2a2e6d37', true], ['0x85d4218d', true], ['0xb4322d52', false], ['0x59fde4b2', false], ['0xffffffff', false]])
    eq(await share.supportsInterface(id), want, 'supportsInterface ' + id);
  const sigs = abi => abi.filter(e => e.type === 'function').map(f => `${f.name}(${f.inputs.map(i => i.type).join(',')})`);
  const coreSigs = new Set(sigs(core.abi)), skip = new Set(['supportsInterface(bytes4)', 'standard()']);
  const prof = sigs(C.abi).filter(s => !coreSigs.has(s) && !skip.has(s));
  eq(prof.length, 17, 'функций профиля');
  eq('0x' + prof.map(s => BigInt(ethers.id(s).slice(0, 10))).reduce((p, q) => p ^ q, 0n).toString(16).padStart(8, '0'), '0x85d4218d', 'идентификатор профиля EQ');
  eq(await share.decimals(), 0n, 'decimals = 0');
  eq(await share.maxSupply(), 1000n, 'объявленные акции');

  // ---------- размещение в пределах объявленных, без окна и ограничения цены ----------
  await send(ADM, 'setWhitelisted', [adm, a, b, c, x], true);
  await send(ADM, 'placeTo', a, 300n);
  await (await usd.connect(B).approve(share.target, ethers.MaxUint256)).wait();
  const tb = await usd.balanceOf(adm);
  await send(ADM, 'placeDvP', b, 200n, U(12345));          // цена — любая
  eq(await usd.balanceOf(adm) - tb, U(12345), 'DvP: оплата на казначейство');
  await send(ADM, 'placeTo', adm, 100n);
  eq(await why(ADM, 'placeTo', c, 401n), 'Bond: exceeds issue size', 'больше объявленных');
  eq(await share.outstandingShares(), 500n, 'в обращении без казначейства');
  await warpTo(BigInt(T0) + 400n * 86400n);
  await send(ADM, 'placeTo', c, 10n);                       // спустя год — тоже можно
  eq(await share.canTransfer(a, b, 1n), 0n, 'торги не закрываются');

  // ---------- снимки ----------
  const t1 = (await send(A, 'transfer', c, 50n)).ts;
  const t2 = (await send(B, 'transfer', a, 20n)).ts;
  await verifySnap('снимки', [BigInt(T0), t1 - 1n, t1, t1 + 1n, t2, t2 + 1n, (await now()) + 100n]);

  // ---------- дивиденд 0 ----------
  const base = await now();
  const rec0 = base + 10n * 86400n, pay0 = base + 12n * 86400n;
  eq(await why(A, 'declareDividend', U(2), rec0, pay0), 'Bond: missing role', 'объявляет только эмитент');
  eq(await why(ADM, 'declareDividend', 0n, rec0, pay0), 'Share: bad dividend amount', 'нулевой дивиденд');
  eq(await why(ADM, 'declareDividend', U(2), base - 1n, pay0), 'Share: record date must be in the future', 'фиксация в прошлом');
  eq(await why(ADM, 'declareDividend', U(2), rec0, rec0 - 1n), 'Share: pay date before record date', 'выплата раньше фиксации');
  const dec = await send(ADM, 'declareDividend', U(2), rec0, pay0);
  ok(dec.events.some(e => e.name === 'DividendDeclared' && e.args.id === 0n), 'событие DividendDeclared');
  divs.push({ perShare: U(2), record: rec0, pay: pay0, treasury: adm });
  eq(await share.dividendCount(), 1n, 'один дивиденд');
  eq(await why(ADM, 'declareDividend', U(1), rec0 - 1n, pay0), 'Share: record date before previous', 'фиксация раньше предыдущей');
  eq(await why(ADM, 'fundDividend', 0n), 'Share: record date not reached', 'внести до фиксации нельзя');
  eq(await why(ADM, 'dividendInfo', 5n), 'Share: no such dividend', 'нет такого дивиденда');
  await verifyDiv('до фиксации', 0);
  await warpTo(rec0 - 3600n);
  await send(A, 'transfer', b, 30n);                        // до фиксации — считается
  await warpTo(rec0 + 3600n);
  await verifyDiv('после фиксации, без изменений', 0);      // ленивое значение: балансы не менялись
  await send(Cc, 'transfer', adm, 5n);                      // выкуп после фиксации — дивиденд не меняет
  await send(A, 'transfer', x, 10n);                        // продажа после фиксации — дивиденд продавцу
  await verifyDiv('после фиксации', 0);
  await (await usd.approve(share.target, ethers.MaxUint256)).wait();
  const total0 = (await share.dividendInfo(0)).totalAmount;
  const fu = await send(ADM, 'fundDividend', 0n);
  ok(fu.events.some(e => e.name === 'DividendFunded' && e.args.amount === total0), 'внесена ровно сумма дивиденда');
  eq(await why(ADM, 'fundDividend', 0n), 'Share: dividend fully funded', 'повторно вносить нечего');
  eq(await share.dividendReserve(), total0, 'резерв дивидендов');
  eq(await why(A, 'claimDividend', 0n), 'Share: pay date not reached', 'до даты выплаты');
  await warpTo(pay0);
  const ua = await usd.balanceOf(a), dueA = await share.dividendDue(0n, a);
  await send(A, 'claimDividend', 0n);
  eq(await usd.balanceOf(a) - ua, dueA, 'A получил дивиденд');
  eq(await why(A, 'claimDividend', 0n), 'Share: nothing to pay', 'повторно нечего');
  eq(await why(ADM, 'claimDividend', 0n), 'Share: nothing to pay', 'казначейство не получает');
  eq(await why(A, 'payDividendBatch', 0n, [b]), 'Bond: missing role', 'пакет — только регистратор');
  await send(ADM, 'payDividendBatch', 0n, [b, c, adm, x, out, b]);
  await verifyDiv('после выплаты', 0);
  eq((await share.dividendInfo(0)).paid, total0, 'дивиденд 0 выплачен полностью');
  eq(await share.dividendReserve(), 0n, 'резерв пуст');

  // ---------- дивиденд 1: аннулирование, арест, пауза ----------
  const b1 = await now();
  const rec1 = b1 + 5n * 86400n, pay1 = rec1;
  await send(ADM, 'declareDividend', U(1), rec1, pay1);
  divs.push({ perShare: U(1), record: rec1, pay: pay1, treasury: adm });
  eq(await why(A, 'cancelTreasuryShares', 1n), 'Bond: missing role', 'аннулирует только эмитент');
  await send(ADM, 'cancelTreasuryShares', 50n);
  eq(await share.totalCancelled(), 50n, 'аннулировано 50');
  eq(await why(ADM, 'placeTo', c, 1000n - (await share.totalSupply()) - 50n + 1n), 'Bond: exceeds issue size', 'аннулированные повторно не размещаются');
  await send(ADM, 'setFrozen', c, true);
  await warpTo(rec1 + 10n);
  await verifyDiv('дивиденд 1 после фиксации', 1);
  const elig1 = (await share.dividendInfo(1)).eligibleShares;
  await send(ADM, 'placeTo', x, 7n);                        // доразмещение после фиксации не меняет дивиденд
  await send(ADM, 'cancelTreasuryShares', 3n);              // аннулирование после фиксации тоже
  eq((await share.dividendInfo(1)).eligibleShares, elig1, 'число участвующих акций зафиксировано на дату фиксации');
  eq(await why(ADM, 'payDividendBatch', 1n, [a]), 'Share: dividend not funded', 'не внесён');
  await send(ADM, 'fundDividend', 1n);
  await send(ADM, 'pause');
  eq(await why(A, 'transfer', b, 1n), 'Bond: paused', 'переводы на паузе');
  const ua1 = await usd.balanceOf(a);
  await send(A, 'claimDividend', 1n);                       // пауза не блокирует дивиденд
  ok(await usd.balanceOf(a) > ua1, 'дивиденд на паузе получен');
  await send(ADM, 'unpause');
  eq(await why(Cc, 'claimDividend', 1n), 'Share: account frozen', 'арестованный не получает сам');
  const uc = await usd.balanceOf(c);
  await send(ADM, 'payDividendBatch', 1n, [b, c]);         // X пока не получил — его дивиденд остаётся в резерве
  eq(await usd.balanceOf(c), uc, 'пакет пропускает арестованного');
  eq(await why(ADM, 'payDividendFrozenTo', 1n, b, out, ethers.id('court')), 'Share: not frozen', 'не арестован');
  eq(await why(ADM, 'payDividendFrozenTo', 1n, c, ethers.ZeroAddress, ethers.id('court')), 'Share: zero payee', 'нулевой получатель');
  const uo = await usd.balanceOf(out), dueC = await share.dividendDue(1n, c);
  ok(dueC > 0n, 'у арестованного C есть дивиденд');
  const fz = await send(ADM, 'payDividendFrozenTo', 1n, c, out, ethers.id('court'));
  eq(await usd.balanceOf(out) - uo, dueC, 'дивиденд C — на адрес по решению');
  ok(fz.events.some(e => e.name === 'DividendPaid' && e.args.payee === out && e.args.reason === ethers.id('court')), 'основание в событии');
  await verifyDiv('дивиденд 1 после выплат', 1);
  await verifyDiv('дивиденд 0 не изменился', 0);
  await verifySnap('снимки в конце', [rec0, rec0 + 1n, rec1, (await now()) + 1n]);
  const accs = []; for (let i = 0n; i < await share.accountsCount(); i++) accs.push(await share.accountAt(i));
  eq(accs.length, new Set(accs).size, 'адреса в списке не повторяются');
  for (const w of ACC) eq(accs.includes(w), !!hist[w], 'список адресов: ' + NAME[w]);

  // ---------- излишек и посторонние токены ----------
  const reserve = await share.dividendReserve();
  eq(reserve, await share.dividendDue(1n, x), 'в резерве — невыплаченный дивиденд X');
  ok(reserve > 0n, 'резерв не пуст');
  await (await usd.transfer(share.target, U(7))).wait();
  eq(await why(A, 'withdrawExcess', a), 'Bond: missing role', 'излишек — только эмитент');
  const ex = await usd.balanceOf(out);
  await send(ADM, 'withdrawExcess', out);
  eq(await usd.balanceOf(out) - ex, U(7), 'выведен ровно излишек');
  eq(await share.dividendReserve(), reserve, 'резерв дивидендов не тронут');
  eq(await why(ADM, 'withdrawExcess', out), 'Share: no excess', 'излишка нет');
  eq(await why(ADM, 'rescueToken', usd.target, out, 1n), 'Bond: use withdrawExcess', 'стейблкоин не выводится через rescueToken');
  eq(await usd.balanceOf(share.target), reserve, 'на контракте ровно резерв невыплаченных дивидендов');
  const ux = await usd.balanceOf(x);
  await send(X, 'claimDividend', 1n);                       // невостребованное можно получить позже
  eq(await usd.balanceOf(x) - ux, reserve, 'X получил дивиденд позже');
  eq(await share.dividendReserve(), 0n, 'резерв пуст');

  console.log(`OrgonShare: проверок ${checks}, ошибок ${fails}`);
  process.exit(fails ? 1 : 0);
})().catch(e => { console.error(e); process.exit(1); });
