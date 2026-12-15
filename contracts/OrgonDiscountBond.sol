// SPDX-License-Identifier: MIT
pragma solidity >=0.8.18 <0.9.0;

import "./ORC200R.sol";

/*
 * ============================================================================
 *  OrgonDiscountBond — токенизированная дисконтная (бескупонная) облигация.
 *  Стандарт: oRC-200R, профиль oRC-200R-DB, версия 1 (standard() = "oRC-200R-DB/1").
 *  Сеть: Orgon (TVM-совместимая, форк Tron). Компилятор: tron-solc 0.8.18, оптимизатор 200.
 *
 *  РАЗВЁРТЫВАТЬ: OrgonDiscountBond (ORC200R — абстрактное ядро, ITRC20 и SafeTRC20
 *  байткода не имеют).
 * ============================================================================
 *
 *  Экономика: купонов нет. Инвестор покупает облигацию ниже номинала и получает
 *  100% номинала при погашении. Цена (Actual/365, простая ставка, как у KASE для
 *  дисконтных бумаг сроком до года):
 *
 *        P(t) = N / (1 + r * D / 365),   D — дней до погашения
 *
 *  Защита инвестора: пауза не блокирует погашение; эмитент не может вывести
 *  стейблкоин под непогашенные облигации (выводится только излишек).
 *
 *  Версия 2 контракта: общее ядро вынесено в ORC200R, добавлены supportsInterface
 *  и standard(). Сигнатуры, события, сообщения об ошибках и поведение версии 1
 *  сохранены.
 * ============================================================================
 */

contract OrgonDiscountBond is ORC200R {
    using SafeTRC20 for ITRC20;

    /// @dev Идентификатор интерфейса профиля oRC-200R-DB (XOR селекторов 25 функций).
    bytes4 internal constant IID_ORC200R_DB = 0xb4322d52;

    // =========================================================================
    //  Параметры выпуска (неизменяемые)
    // =========================================================================
    string public constant FACE_CURRENCY = "USD";
    uint256 public constant BPS = 10_000;
    uint256 public constant YEAR = 365 days;         // Actual/365

    uint256 public immutable faceValue;              // номинал 1 облигации, в ед. стейблкоина
    uint256 public immutable rateBps;                // 500 = 5,00% годовых
    uint256 public immutable issueDate;              // дата начала размещения (unix, сек)
    uint256 public immutable maturityDate;           // дата погашения
    uint256 public immutable placementEndDate;       // окончание первичного размещения
    uint256 public immutable tradingCutoffDate;      // окончание обращения (фиксация реестра)

    // =========================================================================
    //  Состояние профиля
    // =========================================================================
    bool public directSubscriptionEnabled;           // покупка напрямую через subscribe()
    uint256 public totalRedeemed;                    // погашено, шт.
    uint256 public totalCancelled;                   // аннулировано после выкупа, шт.

    event DirectSubscriptionToggled(bool enabled);
    event RedemptionFunded(address indexed from, uint256 amount);
    event Redeemed(address indexed holder, address indexed payee, uint256 bonds, uint256 amount);
    event Cancelled(address indexed from, uint256 bonds);
    event ExcessWithdrawn(address indexed to, uint256 amount);

    // =========================================================================
    //  Конструктор
    // =========================================================================
    /// @notice Условия выпуска.
    struct Terms {
        string name;                     // напр. "XYZ Discount Bond 5% 12.2027"
        string symbol;                   // напр. "XYZDB27"
        address paymentToken;            // стейблкоин (20 байт, без префикса сети 0x73)
        uint256 faceValue;               // номинал 1 облигации в мин. единицах стейблкоина
        uint256 rateBps;                 // доходность, б.п. годовых (500 = 5%)
        uint256 issueDate;               // начало размещения, unix (0 = момент развёртывания)
        uint256 termDays;                // срок обращения, дней (365)
        uint256 placementDays;           // длительность первичного размещения, дней
        uint256 cutoffDaysBeforeMaturity;// за сколько дней до погашения закрываются торги
        uint256 maxSupply;               // объём выпуска, шт.
    }

    /// @notice Все роли (эмитент, регистратор, расчётный агент, пауза) и казначейство
    ///         получает адрес, с которого развёрнут контракт. Передать их другим адресам:
    ///         grantRole() / revokeRole() / setTreasury().
    constructor(Terms memory t) ORC200R(_validated(t).name, t.symbol, t.paymentToken, t.maxSupply) {
        faceValue = t.faceValue;
        rateBps = t.rateBps;

        uint256 start = t.issueDate == 0 ? block.timestamp : t.issueDate;
        issueDate = start;
        maturityDate = start + t.termDays * 1 days;
        placementEndDate = start + t.placementDays * 1 days;
        tradingCutoffDate = start + (t.termDays - t.cutoffDaysBeforeMaturity) * 1 days;
    }

    /// @dev Проверки условий выпуска. Вызывается до конструктора ядра, поэтому порядок
    ///      и сообщения отказов те же, что в версии 1.
    function _validated(Terms memory t) private view returns (Terms memory) {
        require(t.paymentToken.code.length > 0, "Bond: payment token is not a contract");
        require(t.faceValue > 0 && t.maxSupply > 0, "Bond: zero face/supply");
        require(t.rateBps > 0 && t.rateBps < BPS, "Bond: bad rate");
        require(t.termDays > 0, "Bond: zero term");
        require(t.placementDays > 0 && t.placementDays < t.termDays, "Bond: bad placement period");
        require(t.cutoffDaysBeforeMaturity < t.termDays - t.placementDays, "Bond: bad cutoff");
        require(t.faceValue <= type(uint128).max / t.maxSupply, "Bond: face*supply too large");
        return t;
    }

    // =========================================================================
    //  Обнаружение типа токена
    // =========================================================================

    function supportsInterface(bytes4 interfaceId) public view override returns (bool) {
        return interfaceId == IID_ORC200R_DB || super.supportsInterface(interfaceId);
    }

    function standard() external pure override returns (string memory) {
        return "oRC-200R-DB/1";
    }

    // =========================================================================
    //  Цена и аналитика
    // =========================================================================

    /// @notice Цена 1 облигации на момент `timestamp` исходя из доходности rateBps.
    ///         P = N * BPS * YEAR / (BPS * YEAR + rate * secondsToMaturity).
    ///         Округление вниз (в пользу инвестора, < 1 мин. единицы).
    function priceAt(uint256 timestamp) public view returns (uint256) {
        if (timestamp >= maturityDate) return faceValue;
        uint256 t = timestamp < issueDate ? issueDate : timestamp;
        uint256 remaining = maturityDate - t;
        return (faceValue * BPS * YEAR) / (BPS * YEAR + rateBps * remaining);
    }

    /// @notice Текущая расчётная цена 1 облигации в ед. стейблкоина.
    function currentPrice() public view returns (uint256) {
        return priceAt(block.timestamp);
    }

    /// @notice Текущая цена в % от номинала с 4 знаками (952381 = 95,2381%).
    function currentPricePercent() external view returns (uint256) {
        return (currentPrice() * 1_000_000) / faceValue;
    }

    /// @notice Доходность к погашению (б.п. годовых, простая ставка, Actual/365)
    ///         при покупке по цене `price` в момент `timestamp`.
    function yieldBps(uint256 price, uint256 timestamp) public view returns (uint256) {
        require(price > 0 && price <= faceValue, "Bond: bad price");
        require(timestamp < maturityDate, "Bond: matured");
        uint256 remaining = maturityDate - timestamp;
        return ((faceValue - price) * BPS * YEAR) / (price * remaining);
    }

    /// @notice Обязательства эмитента по погашению всех находящихся в обращении облигаций.
    function redemptionLiability() public view returns (uint256) {
        return totalSupply * faceValue;
    }

    /// @notice Сколько стейблкоина уже лежит на контракте для погашения.
    function redemptionReserve() public view returns (uint256) {
        return paymentToken.balanceOf(address(this));
    }

    function isFullyFunded() external view returns (bool) {
        return redemptionReserve() >= redemptionLiability();
    }

    function isMatured() public view returns (bool) {
        return block.timestamp >= maturityDate;
    }

    // =========================================================================
    //  Прямая покупка
    // =========================================================================

    /// @notice Прямая покупка инвестором по расчётной цене (если разрешена эмитентом).
    ///         Инвестор заранее делает approve стейблкоина на адрес этого контракта.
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
    //  Погашение
    // =========================================================================

    /// @notice Эмитент (или любой) вносит стейблкоин на погашение. Предварительно approve.
    function fundRedemption(uint256 amount) external nonReentrant {
        paymentToken.safeTransferFrom(msg.sender, address(this), amount);
        emit RedemptionFunded(msg.sender, amount);
    }

    /// @notice Держатель погашает все свои облигации по номиналу. Не блокируется паузой.
    function redeem() external nonReentrant returns (uint256 amount) {
        amount = _redeem(msg.sender, msg.sender);
    }

    /// @notice Пакетное погашение регистратором: средства уходят на адреса держателей
    ///         (держателям не нужно тратить энергию). Арестованные адреса пропускаются.
    function redeemBatch(address[] calldata holders) external onlyRole(REGISTRAR_ROLE) nonReentrant {
        for (uint256 i = 0; i < holders.length; i++) {
            address h = holders[i];
            if (balanceOf[h] == 0 || frozen[h]) continue;
            _redeem(h, h);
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
        uint256 bonds = balanceOf[holder];
        emit ForcedTransfer(holder, payee, bonds, reason);
        _redeemUnchecked(holder, payee);
    }

    /// @notice Вывод излишка стейблкоина сверх обязательств по непогашенным облигациям.
    function withdrawExcess(address to) external onlyRole(ADMIN_ROLE) nonReentrant {
        require(to != address(0), "Bond: zero address");
        uint256 reserve = redemptionReserve();
        uint256 liability = redemptionLiability();
        require(reserve > liability, "Bond: no excess");
        uint256 excess = reserve - liability;
        paymentToken.safeTransfer(to, excess);
        emit ExcessWithdrawn(to, excess);
    }

    /// @notice Аннулирование облигаций, выкупленных эмитентом (должны быть на казначействе).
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
        require(payment <= faceValue * bonds, "Bond: price above par");
    }

    function _retiredSupply() internal view override returns (uint256) {
        return totalRedeemed + totalCancelled;
    }

    // =========================================================================
    //  Внутренние функции погашения
    // =========================================================================

    function _redeem(address holder, address payee) internal returns (uint256) {
        require(!frozen[holder], "Bond: account frozen");
        return _redeemUnchecked(holder, payee);
    }

    function _redeemUnchecked(address holder, address payee) internal returns (uint256 amount) {
        require(isMatured(), "Bond: not matured");
        uint256 bonds = balanceOf[holder];
        require(bonds > 0, "Bond: nothing to redeem");
        amount = bonds * faceValue;
        require(redemptionReserve() >= amount, "Bond: redemption not funded");
        _burn(holder, bonds);
        totalRedeemed += bonds;
        paymentToken.safeTransfer(payee, amount);
        emit Redeemed(holder, payee, bonds, amount);
    }
}
