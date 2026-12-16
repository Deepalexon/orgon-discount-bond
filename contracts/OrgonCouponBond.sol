// SPDX-License-Identifier: MIT
pragma solidity >=0.8.18 <0.9.0;

import "./ORC200R.sol";

/*
 * ============================================================================
 *  OrgonCouponBond — токенизированная купонная облигация с фиксированной ставкой.
 *  Стандарт: oRC-200R, профиль oRC-200R-CB, версия 1 (standard() = "oRC-200R-CB/1").
 *  Сеть: Orgon (TVM-совместимая, форк Tron). Компилятор: tron-solc 0.8.18, оптимизатор 200.
 *
 *  РАЗВЁРТЫВАТЬ: OrgonCouponBond (ORC200R — абстрактное ядро, ITRC20 и SafeTRC20
 *  байткода не имеют).
 * ============================================================================
 *
 *  Экономика.
 *    - Купоны равные: C = N * couponRateBps / (BPS * couponsPerYear), округление вниз.
 *    - Купонный период: YEAR / couponsPerYear секунд (YEAR = 365 дней; при 2 купонах
 *      в год период — 182,5 дня). Дата k-го купона: issueDate + k * couponPeriod,
 *      k = 1..couponCount. Последний купон выплачивается в дату погашения.
 *    - НКД (накопленный купонный доход) одной облигации на момент t — доля купона
 *      текущего периода, линейно по секундам: C * (t - начало периода) / couponPeriod.
 *    - Размещение по номиналу плюс НКД.
 *
 *  Кому платится купон. Купон k получает тот, кто держит облигации в момент даты
 *  купона k. Торги перед купонами не останавливаются: контракт сам учитывает
 *  балансы на даты купонов. Учёт ленивый: при каждом изменении баланса адреса
 *  контракт сначала начисляет ему купоны всех наступивших с прошлого раза дат
 *  по прежнему балансу (_beforeBalanceChange). Начисленное и невыплаченное — couponsDue().
 *
 *  Выплаты. Эмитент вносит стейблкоин в резерв (fundRedemption) — общий для купонов
 *  и номинала. Держатель забирает купоны сам (claimCoupons) или регистратор
 *  рассылает их пакетом (payCoupons). При погашении держатель получает номинал
 *  вместе со всеми невыплаченными купонами.
 *
 *  Защита инвестора: пауза не блокирует получение купонов и погашение; эмитент
 *  выводит только излишек сверх номинала обращающихся облигаций и начисленных
 *  невыплаченных купонов.
 * ============================================================================
 */

contract OrgonCouponBond is ORC200R {
    using SafeTRC20 for ITRC20;

    /// @dev Идентификатор интерфейса профиля oRC-200R-CB (XOR селекторов 41 функции профиля).
    bytes4 internal constant IID_ORC200R_CB = 0x59fde4b2;

    // =========================================================================
    //  Параметры выпуска (неизменяемые)
    // =========================================================================
    string public constant FACE_CURRENCY = "USD";
    uint256 public constant BPS = 10_000;
    uint256 public constant YEAR = 365 days;

    uint256 public immutable faceValue;              // номинал 1 облигации, в ед. стейблкоина
    uint256 public immutable couponRateBps;          // ставка купона, б.п. годовых (800 = 8%)
    uint256 public immutable couponsPerYear;         // 1, 2, 4 или 12
    uint256 public immutable couponCount;            // число купонов (срок в купонных периодах)
    uint256 public immutable couponPeriod;           // длина купонного периода, сек
    uint256 public immutable couponAmount;           // купон на 1 облигацию, в ед. стейблкоина
    uint256 public immutable issueDate;              // начало размещения и начисления купона
    uint256 public immutable maturityDate;           // дата погашения = дата последнего купона
    uint256 public immutable placementEndDate;       // окончание размещения (не позже 1-го купона)
    uint256 public immutable tradingCutoffDate;      // закрытие торгов перед погашением

    // =========================================================================
    //  Состояние профиля
    // =========================================================================
    bool public directSubscriptionEnabled;
    uint256 public totalRedeemed;                    // погашено, шт.
    uint256 public totalCancelled;                   // аннулировано после выкупа, шт.
    uint256 public totalCouponsPaid;                 // выплачено купонов, в ед. стейблкоина

    // Ленивый учёт купонов
    uint256 private _globalIndex;                    // сколько дат купонов учтено в _globalAccrued
    uint256 private _globalAccrued;                  // начислено купонов всем держателям (учтённые даты)
    mapping(address => uint256) private _couponIndex;// сколько дат купонов учтено для адреса
    mapping(address => uint256) private _couponOwed; // начислено адресу и не выплачено (учтённые даты)

    // Адреса с начисленными и невыплаченными купонами (в т. ч. продавшие облигации)
    address[] private _creditors;
    mapping(address => uint256) private _creditorIndex; // index + 1

    event DirectSubscriptionToggled(bool enabled);
    event RedemptionFunded(address indexed from, uint256 amount);
    event Redeemed(address indexed holder, address indexed payee, uint256 bonds, uint256 amount);
    event CouponPaid(address indexed holder, address indexed payee, uint256 amount, bytes32 reason);
    event Cancelled(address indexed from, uint256 bonds);
    event ExcessWithdrawn(address indexed to, uint256 amount);

    // =========================================================================
    //  Конструктор
    // =========================================================================
    /// @notice Условия выпуска.
    struct Terms {
        string name;                     // напр. "XYZ Coupon Bond 8% 12.2028"
        string symbol;                   // напр. "XYZCB28"
        address paymentToken;            // стейблкоин (20 байт, без префикса сети 0x73)
        uint256 faceValue;               // номинал 1 облигации в мин. единицах стейблкоина
        uint256 couponRateBps;           // ставка купона, б.п. годовых (800 = 8%)
        uint256 couponsPerYear;          // 1, 2, 4 или 12
        uint256 couponCount;             // число купонов: срок = couponCount периодов
        uint256 issueDate;               // начало размещения и начисления, unix (0 = момент развёртывания)
        uint256 placementDays;           // длительность размещения, дней (не длиннее купонного периода)
        uint256 cutoffDaysBeforeMaturity;// за сколько дней до погашения закрываются торги
        uint256 maxSupply;               // объём выпуска, шт.
    }

    /// @notice Все роли и казначейство получает адрес, с которого развёрнут контракт.
    constructor(Terms memory t) ORC200R(_validated(t).name, t.symbol, t.paymentToken, t.maxSupply) {
        faceValue = t.faceValue;
        couponRateBps = t.couponRateBps;
        couponsPerYear = t.couponsPerYear;
        couponCount = t.couponCount;
        uint256 period = YEAR / t.couponsPerYear;
        couponPeriod = period;
        couponAmount = (t.faceValue * t.couponRateBps) / (BPS * t.couponsPerYear);

        uint256 start = t.issueDate == 0 ? block.timestamp : t.issueDate;
        issueDate = start;
        maturityDate = start + t.couponCount * period;
        placementEndDate = start + t.placementDays * 1 days;
        tradingCutoffDate = start + t.couponCount * period - t.cutoffDaysBeforeMaturity * 1 days;
    }

    function _validated(Terms memory t) private view returns (Terms memory) {
        require(t.paymentToken.code.length > 0, "Bond: payment token is not a contract");
        require(t.faceValue > 0 && t.maxSupply > 0, "Bond: zero face/supply");
        require(t.couponRateBps > 0 && t.couponRateBps < BPS, "Bond: bad rate");
        require(
            t.couponsPerYear == 1 || t.couponsPerYear == 2 || t.couponsPerYear == 4 || t.couponsPerYear == 12,
            "Bond: bad coupon frequency"
        );
        require(t.couponCount > 0 && t.couponCount <= 600, "Bond: bad coupon count");
        uint256 period = YEAR / t.couponsPerYear;
        require(t.placementDays > 0 && t.placementDays * 1 days <= period, "Bond: bad placement period");
        require(
            t.cutoffDaysBeforeMaturity * 1 days < period &&
                t.couponCount * period - t.cutoffDaysBeforeMaturity * 1 days > t.placementDays * 1 days,
            "Bond: bad cutoff"
        );
        require(t.faceValue <= type(uint128).max / t.maxSupply, "Bond: face*supply too large");
        require((t.faceValue * t.couponRateBps) / (BPS * t.couponsPerYear) > 0, "Bond: coupon rounds to zero");
        return t;
    }

    // =========================================================================
    //  Обнаружение типа токена
    // =========================================================================

    function supportsInterface(bytes4 interfaceId) public view override returns (bool) {
        return interfaceId == IID_ORC200R_CB || super.supportsInterface(interfaceId);
    }

    function standard() external pure override returns (string memory) {
        return "oRC-200R-CB/1";
    }

    // =========================================================================
    //  Календарь купонов, НКД, цена
    // =========================================================================

    /// @notice Дата купона k (1..couponCount).
    function couponDate(uint256 k) public view returns (uint256) {
        require(k >= 1 && k <= couponCount, "Bond: no such coupon");
        return issueDate + k * couponPeriod;
    }

    /// @notice Сколько дат купонов уже наступило на момент `timestamp`.
    function couponsPassedAt(uint256 timestamp) public view returns (uint256) {
        if (timestamp < issueDate + couponPeriod) return 0;
        uint256 n = (timestamp - issueDate) / couponPeriod;
        return n > couponCount ? couponCount : n;
    }

    function couponsPassed() public view returns (uint256) {
        return couponsPassedAt(block.timestamp);
    }

    /// @notice Дата ближайшего ненаступившего купона; 0 — все купоны наступили.
    function nextCouponDate() external view returns (uint256) {
        uint256 n = couponsPassed();
        return n >= couponCount ? 0 : issueDate + (n + 1) * couponPeriod;
    }

    /// @notice НКД одной облигации на момент `timestamp`, в ед. стейблкоина (округление вниз).
    function accruedInterestAt(uint256 timestamp) public view returns (uint256) {
        if (timestamp <= issueDate || timestamp >= maturityDate) return 0;
        uint256 elapsed = (timestamp - issueDate) % couponPeriod;
        return (couponAmount * elapsed) / couponPeriod;
    }

    function accruedInterest() public view returns (uint256) {
        return accruedInterestAt(block.timestamp);
    }

    /// @notice Цена размещения 1 облигации сейчас: номинал + НКД.
    function currentPrice() public view returns (uint256) {
        return faceValue + accruedInterest();
    }

    // =========================================================================
    //  Купоны: начислено и выплачено
    // =========================================================================

    /// @notice Начисленные и невыплаченные купоны адреса, в ед. стейблкоина.
    function couponsDue(address account) public view returns (uint256) {
        return _couponOwed[account] + balanceOf[account] * couponAmount * (couponsPassed() - _couponIndex[account]);
    }

    /// @notice Начисленные и невыплаченные купоны всех держателей, в ед. стейблкоина.
    function couponLiability() public view returns (uint256) {
        return _globalAccrued + totalSupply * couponAmount * (couponsPassed() - _globalIndex) - totalCouponsPaid;
    }

    /// @notice Адреса с учтёнными невыплаченными купонами, включая тех, кто уже продал облигации.
    ///         Для пакетной выплаты: держатели (holderAt) + этот список.
    function creditorsCount() external view returns (uint256) {
        return _creditors.length;
    }

    function creditorAt(uint256 index) external view returns (address) {
        return _creditors[index];
    }

    /// @notice Держатель забирает свои купоны. Не блокируется паузой.
    function claimCoupons() external nonReentrant returns (uint256 amount) {
        require(!frozen[msg.sender], "Bond: account frozen");
        amount = _payCoupons(msg.sender, msg.sender, bytes32(0));
        require(amount > 0, "Bond: no coupons due");
    }

    /// @notice Пакетная выплата купонов регистратором на адреса держателей.
    ///         Адреса без начисленных купонов и арестованные пропускаются.
    function payCoupons(address[] calldata accounts) external onlyRole(REGISTRAR_ROLE) nonReentrant {
        for (uint256 i = 0; i < accounts.length; i++) {
            if (frozen[accounts[i]]) continue;
            _payCoupons(accounts[i], accounts[i], bytes32(0));
        }
    }

    /// @notice Выплата купонов арестованного адреса по решению суда / ЦД на указанный адрес.
    function payCouponsFrozenTo(address holder, address payee, bytes32 reason)
        external
        onlyRole(REGISTRAR_ROLE)
        nonReentrant
    {
        require(frozen[holder], "Bond: not frozen");
        require(payee != address(0), "Bond: zero payee");
        require(_payCoupons(holder, payee, reason) > 0, "Bond: no coupons due");
    }

    // =========================================================================
    //  Прямая покупка
    // =========================================================================

    /// @notice Прямая покупка по номиналу + НКД (если разрешена эмитентом).
    function subscribe(uint256 bonds) external whenNotPaused nonReentrant returns (uint256 paid) {
        require(directSubscriptionEnabled, "Bond: direct subscription disabled");
        _checkPlacement(msg.sender, bonds);
        paid = currentPrice() * bonds;
        paymentToken.safeTransferFrom(msg.sender, treasury, paid);
        _mint(msg.sender, bonds);
        emit Placed(msg.sender, bonds, paid, 0);
    }

    function setDirectSubscription(bool enabled) external onlyRole(ADMIN_ROLE) {
        directSubscriptionEnabled = enabled;
        emit DirectSubscriptionToggled(enabled);
    }

    // =========================================================================
    //  Резерв и погашение
    // =========================================================================

    /// @notice Взнос стейблкоина в резерв для купонов и погашения. Предварительно approve.
    function fundRedemption(uint256 amount) external nonReentrant {
        paymentToken.safeTransferFrom(msg.sender, address(this), amount);
        emit RedemptionFunded(msg.sender, amount);
    }

    /// @notice Номинал всех обращающихся облигаций.
    function redemptionLiability() public view returns (uint256) {
        return totalSupply * faceValue;
    }

    /// @notice Все обязательства, которые уже можно предъявить или предъявят при погашении:
    ///         номинал обращающихся облигаций + начисленные невыплаченные купоны.
    function totalLiability() public view returns (uint256) {
        return redemptionLiability() + couponLiability();
    }

    function redemptionReserve() public view returns (uint256) {
        return paymentToken.balanceOf(address(this));
    }

    /// @notice Хватает ли резерва на номинал и начисленные купоны.
    function isFullyFunded() external view returns (bool) {
        return redemptionReserve() >= totalLiability();
    }

    function isMatured() public view returns (bool) {
        return block.timestamp >= maturityDate;
    }

    /// @notice Держатель погашает все свои облигации: номинал + невыплаченные купоны. Не блокируется паузой.
    function redeem() external nonReentrant returns (uint256 amount) {
        require(!frozen[msg.sender], "Bond: account frozen");
        amount = _redeemUnchecked(msg.sender, msg.sender, bytes32(0));
    }

    /// @notice Пакетное погашение регистратором. Арестованные и пустые адреса пропускаются.
    function redeemBatch(address[] calldata holders) external onlyRole(REGISTRAR_ROLE) nonReentrant {
        for (uint256 i = 0; i < holders.length; i++) {
            address h = holders[i];
            if (balanceOf[h] == 0 || frozen[h]) continue;
            _redeemUnchecked(h, h, bytes32(0));
        }
    }

    /// @notice Погашение арестованного пакета по решению суда / ЦД на указанный адрес.
    function redeemFrozenTo(address holder, address payee, bytes32 reason)
        external
        onlyRole(REGISTRAR_ROLE)
        nonReentrant
    {
        require(frozen[holder], "Bond: not frozen");
        require(payee != address(0), "Bond: zero payee");
        emit ForcedTransfer(holder, payee, balanceOf[holder], reason);
        _redeemUnchecked(holder, payee, reason);
    }

    /// @notice Вывод излишка сверх номинала обращающихся облигаций и начисленных купонов.
    function withdrawExcess(address to) external onlyRole(ADMIN_ROLE) nonReentrant {
        require(to != address(0), "Bond: zero address");
        uint256 reserve = redemptionReserve();
        uint256 liability = totalLiability();
        require(reserve > liability, "Bond: no excess");
        uint256 excess = reserve - liability;
        paymentToken.safeTransfer(to, excess);
        emit ExcessWithdrawn(to, excess);
    }

    /// @notice Аннулирование облигаций, выкупленных эмитентом (должны быть на казначействе).
    ///         Купоны, начисленные казначейству до аннулирования, остаются за ним.
    function cancelTreasuryBonds(uint256 bonds) external onlyRole(ADMIN_ROLE) {
        _burn(treasury, bonds);
        totalCancelled += bonds;
        emit Cancelled(treasury, bonds);
    }

    // =========================================================================
    //  Хуки ядра
    // =========================================================================

    function _checkPlacementWindow() internal view override {
        require(block.timestamp >= issueDate, "Bond: placement not started");
        require(block.timestamp < placementEndDate, "Bond: placement ended");
    }

    function _tradingClosed() internal view override returns (bool) {
        return block.timestamp >= tradingCutoffDate;
    }

    function _checkPlacementPayment(uint256 bonds, uint256 payment) internal view override {
        require(payment <= currentPrice() * bonds, "Bond: price above par plus accrued");
    }

    function _retiredSupply() internal view override returns (uint256) {
        return totalRedeemed + totalCancelled;
    }

    /// @dev Начисляет купоны наступивших дат по балансу до изменения.
    function _beforeBalanceChange(address account) internal override {
        uint256 passed = couponsPassed();
        if (passed > _globalIndex) {
            _globalAccrued += totalSupply * couponAmount * (passed - _globalIndex);
            _globalIndex = passed;
        }
        uint256 idx = _couponIndex[account];
        if (passed > idx) {
            uint256 bal = balanceOf[account];
            if (bal > 0) {
                _couponOwed[account] += bal * couponAmount * (passed - idx);
                _addCreditor(account);
            }
            _couponIndex[account] = passed;
        }
    }

    // =========================================================================
    //  Внутренние функции
    // =========================================================================

    function _payCoupons(address holder, address payee, bytes32 reason) internal returns (uint256 amount) {
        _beforeBalanceChange(holder);
        amount = _couponOwed[holder];
        if (amount == 0) return 0;
        require(redemptionReserve() >= amount, "Bond: coupon not funded");
        _couponOwed[holder] = 0;
        _removeCreditor(holder);
        totalCouponsPaid += amount;
        paymentToken.safeTransfer(payee, amount);
        emit CouponPaid(holder, payee, amount, reason);
    }

    function _redeemUnchecked(address holder, address payee, bytes32 reason) internal returns (uint256 amount) {
        require(isMatured(), "Bond: not matured");
        uint256 bonds = balanceOf[holder];
        require(bonds > 0, "Bond: nothing to redeem");
        _beforeBalanceChange(holder);
        uint256 coupons = _couponOwed[holder];
        uint256 principal = bonds * faceValue;
        amount = principal + coupons;
        require(redemptionReserve() >= amount, "Bond: redemption not funded");
        _burn(holder, bonds);
        totalRedeemed += bonds;
        if (coupons > 0) {
            _couponOwed[holder] = 0;
            _removeCreditor(holder);
            totalCouponsPaid += coupons;
            emit CouponPaid(holder, payee, coupons, reason);
        }
        paymentToken.safeTransfer(payee, amount);
        emit Redeemed(holder, payee, bonds, principal);
    }

    function _addCreditor(address a) private {
        if (_creditorIndex[a] == 0) {
            _creditors.push(a);
            _creditorIndex[a] = _creditors.length;
        }
    }

    function _removeCreditor(address a) private {
        uint256 idx = _creditorIndex[a];
        if (idx == 0) return;
        uint256 last = _creditors.length;
        if (idx != last) {
            address moved = _creditors[last - 1];
            _creditors[idx - 1] = moved;
            _creditorIndex[moved] = idx;
        }
        _creditors.pop();
        _creditorIndex[a] = 0;
    }
}
