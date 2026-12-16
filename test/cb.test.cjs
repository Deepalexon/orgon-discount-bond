/*
 * Тест OrgonCouponBond (oRC-200R-CB) в локальной EVM.
 * Контракт собирается solc 0.8.18 (оптимизатор 200). Сценарий проходит весь срок выпуска со сдвигом
 * времени: размещение по номиналу + НКД, переводы до и после дат купонов, выплаты держателю, пакетом
 * и по аресту, пауза, аннулирование, вывод излишка, закрытие торгов, погашение.
 * После каждого шага начисленные купоны каждого адреса сверяются с независимой моделью:
 * купон k получает баланс адреса непосредственно перед первым блоком с временем >= даты купона k.
 *
 * Запуск из корня репозитория: npm run test:cb
 */
'use strict';
const fs = require('fs'), path = require('path');
const solc = require('solc');
const ganache = require('ganache');
const { ethers } = require('ethers');

const DIR = path.join(__dirname, '..', 'contracts');
function compile() {
  const sources = {};
  for (const f of ['ORC200R.sol', 'OrgonCouponBond.sol']) sources['contracts/' + f] = { content: fs.readFileSync(path.join(DIR, f), 'utf8') };
  sources['test/MockStable.sol'] = { content: fs.readFileSync(path.join(__dirname, 'MockStable.sol'), 'utf8') };
  const out = JSON.parse(solc.compile(JSON.stringify({ language: 'Solidity', sources, settings: { optimizer: { enabled: true, runs: 200 }, outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object', 'evm.deployedBytecode.object'] } } } })));
  const errs = (out.errors || []).filter(e => e.severity === 'error');
  if (errs.length) throw new Error(errs.map(e => e.formattedMessage).join('\n'));
  return { cb: out.contracts['contracts/OrgonCouponBond.sol'].OrgonCouponBond, core: out.contracts['contracts/ORC200R.sol'].ORC200R, st: out.contracts['test/MockStable.sol'].MockStable };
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
  const { cb, core, st } = compile();
  const runtime = cb.evm.deployedBytecode.object.length / 2;
  console.log('OrgonCouponBond: код развёртывания', cb.evm.bytecode.object.length / 2, 'байт, код контракта', runtime, 'байт');
  ok(runtime <= 24576, 'код контракта не больше 24 576 байт');

  const T0 = Date.UTC(2027, 0, 1) / 1000;
  const provider = new ethers.BrowserProvider(ganache.provider({ logging: { quiet: true }, wallet: { mnemonic: 'test test test test test test test test test test test junk' },
    chain: { vmErrorsOnRPCResponse: true, time: new Date(T0 * 1000) }, miner: { timestampIncrement: 2, blockGasLimit: 30000000 } }));
  const S = await Promise.all([0, 1, 2, 3, 4, 5].map(i => provider.getSigner(i)));
  const [ADM, A, B, C, X, OUT] = S;
  const [adm, a, b, c, x, out] = await Promise.all(S.map(s => s.getAddress()));
  const NAME = { [adm]: 'казначейство', [a]: 'A', [b]: 'B', [c]: 'C', [x]: 'X', [out]: 'OUT' };
  const ACC = [adm, a, b, c, x, out];
  const warp = async s => { await provider.send('evm_increaseTime', [s]); await provider.send('evm_mine', []); };
  const now = async () => parseInt((await provider.send('eth_getBlockByNumber', ['latest', false])).timestamp);
  const warpTo = async t => { const n = await now(); if (t > n) await warp(t - n); };

  const usd = await new ethers.ContractFactory(st.abi, '0x' + st.evm.bytecode.object, ADM).deploy().then(c => c.waitForDeployment());
  const U = v => BigInt(Math.round(v * 1e6));
  for (const s of [ADM, A, B, C, X]) await (await usd.mint(await s.getAddress(), U(1e6))).wait();

  const DAY = 86400n, YEAR = 365n * DAY;
  const issue = BigInt(T0) + DAY;
  const terms = (o = {}) => Object.assign({ name: 'XYZ Coupon Bond 8% 2028', symbol: 'XYZCB28', paymentToken: usd.target, faceValue: U(1000), couponRateBps: 800n,
    couponsPerYear: 4n, couponCount: 4n, issueDate: issue, placementDays: 30n, cutoffDaysBeforeMaturity: 7n, maxSupply: 1000n }, o);
  const F = new ethers.ContractFactory(cb.abi, '0x' + cb.evm.bytecode.object, ADM);
  const TT = '(string,string,address,uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256)';
  const asTuple = t => [t.name, t.symbol, t.paymentToken, t.faceValue, t.couponRateBps, t.couponsPerYear, t.couponCount, t.issueDate, t.placementDays, t.cutoffDaysBeforeMaturity, t.maxSupply];
  const ctorWhy = async o => { const tx = await F.getDeployTransaction(asTuple(terms(o))); try { await provider.call({ ...tx, from: adm }); return null; } catch (e) { return decode(e); } };

  // ---------- конструктор ----------
  eq(await ctorWhy({ paymentToken: x }), 'Bond: payment token is not a contract', 'стейблкоин не контракт');
  eq(await ctorWhy({ faceValue: 0n }), 'Bond: zero face/supply', 'нулевой номинал');
  eq(await ctorWhy({ maxSupply: 0n }), 'Bond: zero face/supply', 'нулевой объём');
  eq(await ctorWhy({ couponRateBps: 0n }), 'Bond: bad rate', 'нулевая ставка');
  eq(await ctorWhy({ couponRateBps: 10000n }), 'Bond: bad rate', 'ставка 100%');
  eq(await ctorWhy({ couponsPerYear: 3n }), 'Bond: bad coupon frequency', '3 купона в год');
  eq(await ctorWhy({ couponCount: 0n }), 'Bond: bad coupon count', '0 купонов');
  eq(await ctorWhy({ couponCount: 601n }), 'Bond: bad coupon count', '601 купон');
  eq(await ctorWhy({ placementDays: 0n }), 'Bond: bad placement period', 'размещение 0 дней');
  eq(await ctorWhy({ placementDays: 92n }), 'Bond: bad placement period', 'размещение длиннее периода (91,25 дня)');
  eq(await ctorWhy({ placementDays: 91n }), null, 'размещение 91 день допустимо');
  eq(await ctorWhy({ cutoffDaysBeforeMaturity: 92n }), 'Bond: bad cutoff', 'закрытие торгов раньше последнего периода');
  eq(await ctorWhy({ couponCount: 1n, placementDays: 60n, cutoffDaysBeforeMaturity: 40n }), 'Bond: bad cutoff', 'закрытие торгов до конца размещения');
  eq(await ctorWhy({ couponCount: 1n, placementDays: 60n, cutoffDaysBeforeMaturity: 31n }), null, 'закрытие торгов после конца размещения');
  eq(await ctorWhy({ faceValue: 2n ** 127n, maxSupply: 3n }), 'Bond: face*supply too large', 'номинал × объём');
  eq(await ctorWhy({ faceValue: 100n, couponRateBps: 1n }), 'Bond: coupon rounds to zero', 'купон округляется до нуля');
  eq(await ctorWhy({ couponsPerYear: 12n, couponCount: 600n, placementDays: 30n, cutoffDaysBeforeMaturity: 30n }), null, '50 лет ежемесячных купонов');

  // ---------- развёртывание ----------
  const bond = await F.deploy(asTuple(terms())).then(c => c.waitForDeployment());
  const rcpt = await bond.deploymentTransaction().wait();
  console.log('Газ развёртывания в EVM:', rcpt.gasUsed.toString());
  const iface = bond.interface;
  const as = s => bond.connect(s);
  const why = async (s, fn, ...args) => { try { await as(s)[fn].staticCall(...args); return null; } catch (e) { return decode(e); } };
  const send = async (s, fn, ...args) => {
    const r = await (await as(s)[fn](...args)).wait();
    const blk = await provider.getBlock(r.blockNumber);
    for (const l of r.logs) {
      if (l.address !== bond.target) continue;
      const ev = iface.parseLog(l);
      if (ev.name === 'Transfer') model.move(ev.args.from, ev.args.to, ev.args.value, BigInt(blk.timestamp));
      if (ev.name === 'CouponPaid') model.paid[ev.args.holder] = (model.paid[ev.args.holder] || 0n) + ev.args.amount;
    }
    return { r, ts: BigInt(blk.timestamp), events: r.logs.filter(l => l.address === bond.target).map(l => iface.parseLog(l)) };
  };

  const P = await bond.couponPeriod(), Cp = await bond.couponAmount();
  eq(P, YEAR / 4n, 'купонный период = год / 4');
  eq(Cp, U(20), 'купон = 1000 × 8% / 4 = 20 USD');
  eq(await bond.issueDate(), issue, 'issueDate');
  eq(await bond.maturityDate(), issue + 4n * P, 'погашение = 4 периода');
  eq(await bond.placementEndDate(), issue + 30n * DAY, 'конец размещения');
  eq(await bond.tradingCutoffDate(), issue + 4n * P - 7n * DAY, 'закрытие торгов');
  for (let k = 1n; k <= 4n; k++) eq(await bond.couponDate(k), issue + k * P, 'дата купона ' + k);
  // граница: купон k наступает ровно в свою дату
  for (const [t, n] of [[issue + P - 1n, 0n], [issue + P, 1n], [issue + 2n * P - 1n, 1n], [issue + 2n * P, 2n], [issue + 4n * P, 4n], [issue + 9n * P, 4n], [issue - 1n, 0n]])
    eq(await bond.couponsPassedAt(t), n, 'купонов наступило к ' + (t - issue));
  eq(await why(ADM, 'couponDate', 0n), 'Bond: no such coupon', 'купона 0 нет');
  eq(await why(ADM, 'couponDate', 5n), 'Bond: no such coupon', 'купона 5 нет');
  eq(await bond.standard(), 'oRC-200R-CB/1', 'standard()');
  for (const [id, want] of [['0x01ffc9a7', true], ['0x36372b07', true], ['0x2a2e6d37', true], ['0x59fde4b2', true], ['0xb4322d52', false], ['0xffffffff', false]])
    eq(await bond.supportsInterface(id), want, 'supportsInterface ' + id);
  // идентификатор профиля = XOR селекторов функций профиля
  const sigs = abi => abi.filter(e => e.type === 'function').map(f => `${f.name}(${f.inputs.map(i => i.type).join(',')})`);
  const coreSigs = new Set(sigs(core.abi)), skip = new Set(['BPS()', 'YEAR()', 'FACE_CURRENCY()', 'supportsInterface(bytes4)', 'standard()']);
  const prof = sigs(cb.abi).filter(s => !coreSigs.has(s) && !skip.has(s));
  eq(prof.length, 41, 'функций профиля');
  eq('0x' + prof.map(s => BigInt(ethers.id(s).slice(0, 10))).reduce((p, q) => p ^ q, 0n).toString(16).padStart(8, '0'), '0x59fde4b2', 'идентификатор профиля CB');
  const coreId = sigs(core.abi).filter(s => !['supportsInterface(bytes4)', 'standard()', 'name()', 'symbol()', 'decimals()', 'totalSupply()', 'balanceOf(address)', 'transfer(address,uint256)', 'transferFrom(address,address,uint256)', 'approve(address,uint256)', 'allowance(address,address)'].includes(s))
    .filter(s => !/^(ADMIN|REGISTRAR|SETTLEMENT|PAUSER)_ROLE\(\)$/.test(s));
  eq('0x' + coreId.map(s => BigInt(ethers.id(s).slice(0, 10))).reduce((p, q) => p ^ q, 0n).toString(16).padStart(8, '0'), '0x2a2e6d37', 'ядро не изменилось (идентификатор)');

  // ---------- модель начислений ----------
  const model = {
    hist: {},                       // адрес -> [[время, баланс после]]
    paid: {},
    move(from, to, v, ts) {
      for (const [who, d] of [[from, -v], [to, v]]) {
        if (who === ethers.ZeroAddress) continue;
        const h = this.hist[who] || (this.hist[who] = [[0n, 0n]]);
        h.push([ts, h[h.length - 1][1] + d]);
      }
    },
    balBefore(who, t) { const h = this.hist[who] || [[0n, 0n]]; let bal = 0n; for (const [ts, v] of h) if (ts < t) bal = v; return bal; },
    due(who, passed) {
      let s = 0n;
      for (let k = 1n; k <= passed; k++) s += this.balBefore(who, issue + k * P) * Cp;
      return s - (this.paid[who] || 0n);
    }
  };
  const verify = async label => {
    // число наступивших купонов берётся у контракта (время вызова = время следующего блока);
    // модель проверяет, кому и сколько начислено
    const passed = await bond.couponsPassed();
    let sum = 0n;
    for (const w of ACC) {
      const d = await bond.couponsDue(w);
      eq(d, model.due(w, passed), `${label}: начислено ${NAME[w]}`);
      sum += d;
    }
    eq(await bond.couponLiability(), sum, `${label}: couponLiability = сумма начислений`);
    const ts = await bond.totalSupply(); let bals = 0n;
    for (const w of ACC) bals += await bond.balanceOf(w);
    eq(ts, bals, `${label}: totalSupply = сумма балансов`);
  };

  // ---------- до начала размещения ----------
  await send(ADM, 'setWhitelisted', [adm, a, b, c, x], true);
  eq(await why(ADM, 'placeTo', a, 10n), 'Bond: placement not started', 'размещение до начала');
  eq(await bond.accruedInterest(), 0n, 'НКД до начала');
  eq(await bond.currentPrice(), U(1000), 'цена до начала = номинал');
  eq(await bond.nextCouponDate(), issue + P, 'ближайший купон');

  // ---------- размещение: номинал + НКД ----------
  await warpTo(Number(issue + 10n * DAY));
  const t10 = issue + 10n * DAY;
  eq(await bond.accruedInterestAt(t10), Cp * 10n * DAY / P, 'НКД через 10 дней');
  eq(await bond.accruedInterestAt(issue + P + 5n), Cp * 5n / P, 'НКД после купона считается заново');
  eq(await bond.accruedInterestAt(issue + 4n * P), 0n, 'НКД в дату погашения');
  await send(ADM, 'placeTo', a, 100n);
  await send(ADM, 'placeTo', adm, 20n);
  // DvP: не выше номинала + НКД
  const price = await bond.currentPrice();
  await (await usd.connect(B).approve(bond.target, ethers.MaxUint256)).wait();
  eq(await why(ADM, 'placeDvP', b, 50n, (U(1000) + Cp) * 50n), 'Bond: price above par plus accrued', 'DvP выше номинала + НКД');
  const tb0 = await usd.balanceOf(adm);
  await send(ADM, 'placeDvP', b, 50n, U(1000) * 50n);
  eq(await usd.balanceOf(adm) - tb0, U(1000) * 50n, 'DvP: оплата на казначейство');
  // прямая покупка по номиналу + НКД
  eq(await why(C, 'subscribe', 10n), 'Bond: direct subscription disabled', 'прямая покупка выключена');
  await send(ADM, 'setDirectSubscription', true);
  await (await usd.connect(C).approve(bond.target, ethers.MaxUint256)).wait();
  const tc0 = await usd.balanceOf(adm);
  const sub = await send(C, 'subscribe', 10n);
  const exp = (U(1000) + Cp * (sub.ts - issue) / P) * 10n;
  eq(await usd.balanceOf(adm) - tc0, exp, 'прямая покупка: номинал + НКД на момент блока');
  ok(price >= U(1000) && exp > U(1000) * 10n, 'НКД при размещении положительный');
  await send(A, 'transfer', b, 30n);
  await verify('период 1');
  eq(await bond.couponsPassed(), 0n, 'купонов ещё не было');
  eq(await bond.couponLiability(), 0n, 'обязательств по купонам ещё нет');
  eq(await why(A, 'claimCoupons'), 'Bond: no coupons due', 'нечего получать до первого купона');

  // ---------- купон 1 ----------
  await warpTo(Number(issue + 31n * DAY));
  eq(await why(ADM, 'placeTo', a, 1n), 'Bond: placement ended', 'размещение закончилось');
  await warpTo(Number(issue + P));
  eq(await bond.couponsPassed(), 1n, 'купон 1 наступил');
  await verify('после купона 1');
  eq(await bond.couponsDue(a), 70n * Cp, 'A: 70 облигаций × 20');
  eq(await bond.couponsDue(b), 80n * Cp, 'B: 80 облигаций × 20');
  eq(await bond.couponLiability(), 180n * Cp, 'всего 180 облигаций × 20');
  eq(await bond.nextCouponDate(), issue + 2n * P, 'следующий купон 2');
  eq(await bond.isFullyFunded(), false, 'резерв пуст');
  eq(await why(A, 'claimCoupons'), 'Bond: coupon not funded', 'купон не внесён');
  await (await usd.approve(bond.target, ethers.MaxUint256)).wait();
  await send(ADM, 'fundRedemption', U(5000));
  const ua0 = await usd.balanceOf(a);
  const cl = await send(A, 'claimCoupons');
  eq(await usd.balanceOf(a) - ua0, 70n * Cp, 'A получил 1400 USD');
  ok(cl.events.some(e => e.name === 'CouponPaid' && e.args.holder === a && e.args.payee === a && e.args.amount === 70n * Cp), 'событие CouponPaid');
  eq(await why(A, 'claimCoupons'), 'Bond: no coupons due', 'повторно нечего получать');
  eq(await why(A, 'payCoupons', [b]), 'Bond: missing role', 'пакет — только регистратор');
  const ub0 = await usd.balanceOf(b), uc0 = await usd.balanceOf(c);
  await send(ADM, 'payCoupons', [b, c, x, b]);
  eq(await usd.balanceOf(b) - ub0, 80n * Cp, 'B получил пакетом');
  eq(await usd.balanceOf(c) - uc0, 10n * Cp, 'C получил пакетом');
  eq(await bond.totalCouponsPaid(), 160n * Cp, 'выплачено 160 × 20');
  await verify('после выплат купона 1');

  // ---------- переводы вокруг купона 2 ----------
  await warpTo(Number(issue + 2n * P - 3600n));
  await send(B, 'transfer', a, 80n);                   // B продал всё до даты купона
  await warpTo(Number(issue + 2n * P + 3600n));
  await send(C, 'transfer', b, 10n);                   // C продал всё после даты купона
  await send(A, 'transfer', b, 50n);                   // A продал часть после даты купона
  await verify('после купона 2');
  eq(await bond.couponsDue(a), 150n * Cp, 'A: купон 2 на 150 облигаций');
  eq(await bond.couponsDue(b), 0n, 'B продал до даты — купона 2 нет');
  eq(await bond.couponsDue(c), 10n * Cp, 'C продал после даты — купон 2 его');
  eq(await bond.couponsDue(adm), 40n * Cp, 'казначейство: купоны 1 и 2 на 20');
  eq(await bond.balanceOf(c), 0n, 'у C облигаций нет');
  const cred = []; for (let i = 0n; i < await bond.creditorsCount(); i++) cred.push(await bond.creditorAt(i));
  ok(cred.includes(c), 'C в списке получателей купонов');
  const holders = []; for (let i = 0n; i < await bond.holdersCount(); i++) holders.push(await bond.holderAt(i));
  ok(!holders.includes(c), 'C нет в реестре держателей');
  await send(ADM, 'payCoupons', [c]);
  eq(await bond.couponsDue(c), 0n, 'C получил купон после продажи');
  const cred2 = []; for (let i = 0n; i < await bond.creditorsCount(); i++) cred2.push(await bond.creditorAt(i));
  ok(!cred2.includes(c), 'C убран из списка после выплаты');
  await verify('после выплаты C');

  // ---------- аннулирование выкупленных облигаций ----------
  eq(await why(A, 'cancelTreasuryBonds', 5n), 'Bond: missing role', 'аннулирование — только эмитент');
  await send(ADM, 'cancelTreasuryBonds', 5n);
  eq(await bond.totalCancelled(), 5n, 'аннулировано 5');
  eq(await bond.couponsDue(adm), 40n * Cp, 'начисленное казначейству остаётся');
  await verify('после аннулирования');

  // ---------- купон 3: арест и пауза ----------
  await warpTo(Number(issue + 3n * P + 100n));
  await send(ADM, 'setFrozen', a, true);
  await send(ADM, 'fundRedemption', U(20000));
  await verify('после купона 3');
  eq(await bond.couponsDue(a), (150n + 100n) * Cp, 'A: купоны 2 и 3');
  eq(await why(A, 'claimCoupons'), 'Bond: account frozen', 'арестованный не получает сам');
  const ua1 = await usd.balanceOf(a);
  await send(ADM, 'payCoupons', [a, b]);
  eq(await usd.balanceOf(a), ua1, 'пакет пропускает арестованного');
  eq(await why(ADM, 'payCouponsFrozenTo', b, out, ethers.id('court')), 'Bond: not frozen', 'не арестован');
  eq(await why(ADM, 'payCouponsFrozenTo', a, ethers.ZeroAddress, ethers.id('court')), 'Bond: zero payee', 'нулевой получатель');
  const uo0 = await usd.balanceOf(out);
  const fz = await send(ADM, 'payCouponsFrozenTo', a, out, ethers.id('court'));
  eq(await usd.balanceOf(out) - uo0, 250n * Cp, 'купоны A — на адрес по решению');
  ok(fz.events.some(e => e.name === 'CouponPaid' && e.args.reason === ethers.id('court')), 'основание в событии');
  eq(await why(ADM, 'payCouponsFrozenTo', a, out, ethers.id('court')), 'Bond: no coupons due', 'повторно нечего');
  await send(ADM, 'pause');
  eq(await why(B, 'transfer', a, 1n), 'Bond: paused', 'переводы на паузе');
  eq(await bond.couponsDue(adm) > 0n, true, 'у казначейства есть купоны');
  await send(ADM, 'payCoupons', [adm]);           // выплата не блокируется паузой
  eq(await bond.couponsDue(adm), 0n, 'выплата на паузе прошла');
  await send(ADM, 'unpause');
  await verify('после паузы');

  // ---------- вывод излишка ----------
  eq(await why(A, 'withdrawExcess', a), 'Bond: missing role', 'излишек — только эмитент');
  const liab = await bond.totalLiability(), res = await bond.redemptionReserve();
  eq(liab, (await bond.totalSupply()) * U(1000) + await bond.couponLiability(), 'totalLiability');
  eq(await why(ADM, 'withdrawExcess', adm), 'Bond: no excess', 'резерв меньше обязательств — излишка нет');
  ok(res < liab, 'резерв меньше номинала');

  // ---------- закрытие торгов и погашение ----------
  await warpTo(Number(issue + 4n * P - 7n * DAY));
  eq(await why(B, 'transfer', adm, 1n), 'Bond: trading closed (record date)', 'торги закрыты');
  eq(await bond.canTransfer(b, adm, 1n), 2n, 'canTransfer = 2');
  eq(await why(B, 'redeem'), 'Bond: not matured', 'погашение до срока');
  await warpTo(Number(issue + 4n * P));
  eq(await bond.couponsPassed(), 4n, 'все купоны наступили');
  eq(await bond.nextCouponDate(), 0n, 'купонов больше нет');
  eq(await bond.isMatured(), true, 'срок погашения');
  await verify('в дату погашения');
  eq(await why(B, 'redeem'), 'Bond: redemption not funded', 'погашение не внесено');
  const need = (await bond.totalLiability()) - (await bond.redemptionReserve());
  await send(ADM, 'fundRedemption', need + U(123));
  eq(await bond.isFullyFunded(), true, 'резерв полный');
  const ex0 = await usd.balanceOf(adm);
  await send(ADM, 'withdrawExcess', adm);
  eq(await usd.balanceOf(adm) - ex0, U(123), 'выведен ровно излишек');
  eq(await bond.redemptionReserve(), await bond.totalLiability(), 'резерв = обязательства');
  // B погашает сам: номинал + купоны 3 и 4
  const bBonds = await bond.balanceOf(b), bDue = await bond.couponsDue(b), ub2 = await usd.balanceOf(b);
  const rd = await send(B, 'redeem');
  eq(await usd.balanceOf(b) - ub2, bBonds * U(1000) + bDue, 'B: номинал + купоны');
  ok(rd.events.some(e => e.name === 'Redeemed' && e.args.amount === bBonds * U(1000)) && rd.events.some(e => e.name === 'CouponPaid' && e.args.amount === bDue), 'события Redeemed и CouponPaid');
  eq(await why(B, 'redeem'), 'Bond: nothing to redeem', 'повторное погашение');
  // арестованный A — по решению
  eq(await why(A, 'redeem'), 'Bond: account frozen', 'арестованный не погашает сам');
  const aBonds = await bond.balanceOf(a), aDue = await bond.couponsDue(a), uo1 = await usd.balanceOf(out);
  await send(ADM, 'redeemFrozenTo', a, out, ethers.id('court'));
  eq(await usd.balanceOf(out) - uo1, aBonds * U(1000) + aDue, 'A погашен на адрес по решению');
  // казначейство — пакетом
  await send(ADM, 'redeemBatch', [adm, a, b, x]);
  eq(await bond.totalSupply(), 0n, 'все облигации погашены');
  eq(await bond.couponLiability(), 0n, 'купоны выплачены');
  eq(await bond.redemptionReserve(), 0n, 'резерв израсходован ровно');
  eq(await bond.totalRedeemed() + await bond.totalCancelled(), 180n, 'погашено + аннулировано = размещено');
  await verify('после погашения');
  const paidModel = Object.values(model.paid).reduce((p, q) => p + q, 0n);
  eq(await bond.totalCouponsPaid(), paidModel, 'totalCouponsPaid = сумма событий CouponPaid');
  eq(paidModel, (180n * 2n + 175n * 2n) * Cp, 'купоны 1–2 на 180 облигаций, 3–4 на 175 (5 аннулированы между купонами 2 и 3)');

  console.log(`OrgonCouponBond: проверок ${checks}, ошибок ${fails}`);
  process.exit(fails ? 1 : 0);
})().catch(e => { console.error(e); process.exit(1); });
