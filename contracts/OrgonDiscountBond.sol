// SPDX-License-Identifier: MIT
pragma solidity >=0.8.18 <0.9.0;

/*
 * ============================================================================
 *  OrgonDiscountBond — токенизированная дисконтная (бескупонная) облигация
 *  Сеть: Orgon (TVM-совместимая, форк Tron). Компилятор: tron-solc 0.8.x
 *
 *  ДЕПЛОИТЬ: OrgonDiscountBond (не ITRC20 и не SafeTRC20 — у них нет байткода)
 * ============================================================================
 *
 *  Параметры выпуска (задаются в конструкторе):
 *    - Валюта номинала ............ USD
 *    - Номинал 1 облигации ........ faceValue (в минимальных единицах стейблкоина,
 *                                   напр. 1000 USD = 1000 * 10^6 при 6 знаках)
 *    - Срок обращения ............. 365 дней
 *    - Доходность ................. 5,00% годовых (rateBps = 500)
 *    - Расчёты .................... TRC20-стейблкоин
 *                                   oGzWavE88hA7jJYPhp6c4Ws6m9P6dZNGih
 *                                   (hex20: 0x0159e242fad6b28a3dd7f05414e79d7a4078c3b2)
 *    - Площадка ................... KASE
 *
 *  Экономика дисконтной облигации:
 *    Купонов нет. Инвестор покупает облигацию ниже номинала и получает
 *    100% номинала при погашении. Доход 5% годовых заложен в дисконт.
 *    Цена размещения (база Actual/365, простая ставка, как у KASE для
 *    дисконтных бумаг сроком до 1 года):
 *
 *        P(t) = N / (1 + r * D / 365),   D — дней до погашения
 *
 *    В дату выпуска: P = N / 1,05 = 95,2381% номинала.
 *
 *  Роли:
 *    ADMIN       — эмитент (рекомендуется мультисиг): параметры, роли, пауза
 *    REGISTRAR   — центральный депозитарий / регистратор: KYC-whitelist,
 *                  заморозка (арест), принудительный перевод, размещение,
 *                  погашение пакетом
 *    SETTLEMENT  — расчётный агент KASE / клиринг: расчёты по сделкам
 *                  (DvP: облигации против стейблкоина атомарно)
 *    PAUSER      — экстренная остановка обращения
 *
 *  Защита инвестора: пауза НЕ блокирует погашение; эмитент не может вывести
 *  стейблкоин, внесённый на погашение, пока облигации не погашены
 *  (выводится только излишек сверх обязательств).
 * ============================================================================
 */

contract OrgonDiscountBond {
    using SafeTRC20 for ITRC20;

    // =========================================================================
    //  TRC20-интерфейс облигации (1 токен = 1 облигация, decimals = 0)
    // =========================================================================
    string public name;
    string public symbol;
    uint8 public constant decimals = 0;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    // =========================================================================
    //  Параметры выпуска (неизменяемые)
    // =========================================================================
    string public constant FACE_CURRENCY = "USD";
    uint256 public constant BPS = 10_000;
    uint256 public constant YEAR = 365 days;         // Actual/365

    ITRC20 public immutable paymentToken;            // TRC20-стейблкоин
    uint8 public immutable paymentDecimals;
    uint256 public immutable faceValue;              // номинал 1 облигации, в ед. стейблкоина
    uint256 public immutable rateBps;                // 500 = 5,00% годовых
    uint256 public immutable issueDate;              // дата начала размещения (unix, сек)
    uint256 public immutable maturityDate;           // дата погашения
    uint256 public immutable placementEndDate;       // окончание первичного размещения
    uint256 public immutable tradingCutoffDate;      // окончание обращения (фиксация реестра)
    uint256 public immutable maxSupply;              // объём выпуска, шт.

    string public isin;                              // присваивается ЦД после регистрации
    address public treasury;                         // счёт эмитента для поступлений

    // =========================================================================
    //  Роли
    // =========================================================================
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    bytes32 public constant REGISTRAR_ROLE = keccak256("REGISTRAR_ROLE");
    bytes32 public constant SETTLEMENT_ROLE = keccak256("SETTLEMENT_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");

    mapping(bytes32 => mapping(address => bool)) private _roles;

    event RoleGranted(bytes32 indexed role, address indexed account, address indexed sender);
    event RoleRevoked(bytes32 indexed role, address indexed account, address indexed sender);

    // =========================================================================
    //  Состояние
    // =========================================================================
    mapping(address => bool) public whitelisted;     // прошёл KYC у брокера / ЦД
    mapping(address => bool) public frozen;          // арест / блокировка
    bool public paused;
    bool public directSubscriptionEnabled;           // покупка напрямую через subscribe()
    bool public freeTransfersEnabled;                // переводы между кошельками вне KASE
    uint256 public totalRedeemed;                    // погашено, шт.
    uint256 public totalCancelled;                   // аннулировано после выкупа, шт.

    // Реестр держателей (для сверки с реестром ЦД и пакетного погашения)
    address[] private _holders;
    mapping(address => uint256) private _holderIndex; // index + 1; 0 = нет в реестре

    uint256 private _lock = 1;

    // =========================================================================
    //  События
    // =========================================================================
    event Whitelisted(address indexed account, bool status);
    event Frozen(address indexed account, bool status);
    event Paused(bool status);
    event IsinSet(string isin);
    event TreasuryChanged(address indexed treasury);
    event DirectSubscriptionToggled(bool enabled);
    event FreeTransfersToggled(bool enabled);
    event Placed(address indexed investor, uint256 bonds, uint256 paid, uint8 channel); // 0 subscribe, 1 registrar, 2 KASE DvP
    event TradeSettled(address indexed seller, address indexed buyer, uint256 bonds, uint256 payment, bytes32 indexed tradeRef);
    event ForcedTransfer(address indexed from, address indexed to, uint256 bonds, bytes32 indexed reason);
    event RedemptionFunded(address indexed from, uint256 amount);
    event Redeemed(address indexed holder, address indexed payee, uint256 bonds, uint256 amount);
    event Cancelled(address indexed from, uint256 bonds);
    event ExcessWithdrawn(address indexed to, uint256 amount);

    // =========================================================================
    //  Модификаторы
    // =========================================================================
    modifier onlyRole(bytes32 role) {
        require(_roles[role][msg.sender], "Bond: missing role");
        _;
    }

    modifier whenNotPaused() {
        require(!paused, "Bond: paused");
        _;
    }

    modifier nonReentrant() {
        require(_lock == 1, "Bond: reentrant call");
        _lock = 2;
        _;
        _lock = 1;
    }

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
        uint256 issueDate;               // начало размещения, unix (0 = момент деплоя)
        uint256 termDays;                // срок обращения, дней (365)
        uint256 placementDays;           // длительность первичного размещения, дней
        uint256 cutoffDaysBeforeMaturity;// за сколько дней до погашения закрываются торги
        uint256 maxSupply;               // объём выпуска, шт.
    }

    /// @notice Все служебные роли (эмитент, регистратор, расчётный агент, пауза) и
    ///         казначейство изначально принадлежат адресу, с которого развёрнут контракт.
    ///         Передать их другим адресам: grantRole() / revokeRole() / setTreasury().
    ///         Инвесторы в конструкторе не указываются — они добавляются в whitelist
    ///         и получают облигации при покупке.
    constructor(Terms memory t) {
        require(t.paymentToken.code.length > 0, "Bond: payment token is not a contract");
        require(t.faceValue > 0 && t.maxSupply > 0, "Bond: zero face/supply");
        require(t.rateBps > 0 && t.rateBps < BPS, "Bond: bad rate");
        require(t.termDays > 0, "Bond: zero term");
        require(t.placementDays > 0 && t.placementDays < t.termDays, "Bond: bad placement period");
        require(t.cutoffDaysBeforeMaturity < t.termDays - t.placementDays, "Bond: bad cutoff");
        require(t.faceValue <= type(uint128).max / t.maxSupply, "Bond: face*supply too large");

        name = t.name;
        symbol = t.symbol;
        paymentToken = ITRC20(t.paymentToken);
        paymentDecimals = ITRC20(t.paymentToken).decimals();
        faceValue = t.faceValue;
        rateBps = t.rateBps;

        uint256 start = t.issueDate == 0 ? block.timestamp : t.issueDate;
        issueDate = start;
        maturityDate = start + t.termDays * 1 days;
        placementEndDate = start + t.placementDays * 1 days;
        tradingCutoffDate = start + (t.termDays - t.cutoffDaysBeforeMaturity) * 1 days;
        maxSupply = t.maxSupply;
        treasury = msg.sender;

        _grant(ADMIN_ROLE, msg.sender);
        _grant(PAUSER_ROLE, msg.sender);
        _grant(REGISTRAR_ROLE, msg.sender);
        _grant(SETTLEMENT_ROLE, msg.sender);

        freeTransfersEnabled = true;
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

    function holdersCount() external view returns (uint256) {
        return _holders.length;
    }

    function holderAt(uint256 index) external view returns (address) {
        return _holders[index];
    }

    function hasRole(bytes32 role, address account) external view returns (bool) {
        return _roles[role][account];
    }

    // =========================================================================
    //  TRC20: переводы с ограничениями ценной бумаги
    // =========================================================================

    function transfer(address to, uint256 amount) external returns (bool) {
        require(freeTransfersEnabled, "Bond: transfers via KASE only");
        _checkTradable(msg.sender, to);
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(freeTransfersEnabled, "Bond: transfers via KASE only");
        _checkTradable(from, to);
        require(!frozen[msg.sender], "Bond: spender frozen");
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "Bond: allowance exceeded");
            allowance[from][msg.sender] = allowed - amount;
        }
        _move(from, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    /// @notice Проверка, пройдёт ли перевод (для брокеров и KASE до отправки транзакции).
    ///         Возвращает 0 = OK либо код причины.
    function canTransfer(address from, address to, uint256 amount) external view returns (uint8) {
        if (paused) return 1;
        if (block.timestamp >= tradingCutoffDate) return 2;
        if (!whitelisted[from] || !whitelisted[to]) return 3;
        if (frozen[from] || frozen[to]) return 4;
        if (balanceOf[from] < amount) return 5;
        if (from == to || to == address(0) || to == address(this)) return 6;
        return 0;
    }

    // =========================================================================
    //  Первичное размещение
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

    /// @notice Зачисление облигаций регистратором после расчётов вне цепи
    ///         (напр. размещение на KASE с расчётами в фиате через клиринг).
    function placeTo(address investor, uint256 bonds) external onlyRole(REGISTRAR_ROLE) whenNotPaused {
        _checkPlacement(investor, bonds);
        _mint(investor, bonds);
        emit Placed(investor, bonds, 0, 1);
    }

    /// @notice Размещение на аукционе KASE с расчётами DvP в стейблкоине:
    ///         атомарно списывает `payment` с инвестора на казначейство и зачисляет облигации.
    ///         `payment` — итог аукциона (цена отсечения × количество).
    function placeDvP(address investor, uint256 bonds, uint256 payment)
        external
        onlyRole(SETTLEMENT_ROLE)
        whenNotPaused
        nonReentrant
    {
        _checkPlacement(investor, bonds);
        require(payment <= faceValue * bonds, "Bond: price above par");
        paymentToken.safeTransferFrom(investor, treasury, payment);
        _mint(investor, bonds);
        emit Placed(investor, bonds, payment, 2);
    }

    // =========================================================================
    //  Вторичные торги на KASE: расчёты DvP
    // =========================================================================

    /// @notice Расчёт сделки KASE «поставка против платежа»: облигации seller → buyer,
    ///         стейблкоин buyer → seller, атомарно. Покупатель заранее даёт approve
    ///         стейблкоина на адрес этого контракта. Allowance облигаций от продавца
    ///         не требуется: продавец даёт поручение через брокера/KASE.
    /// @param tradeRef Номер сделки в торговой системе KASE (для сверки).
    function settleDvP(address seller, address buyer, uint256 bonds, uint256 payment, bytes32 tradeRef)
        external
        onlyRole(SETTLEMENT_ROLE)
        whenNotPaused
        nonReentrant
    {
        _checkTradable(seller, buyer);
        _move(seller, buyer, bonds);
        paymentToken.safeTransferFrom(buyer, seller, payment);
        emit TradeSettled(seller, buyer, bonds, payment, tradeRef);
    }

    /// @notice Расчёт сделки, оплата по которой прошла вне цепи (фиат через клиринг KASE).
    function settleFOP(address seller, address buyer, uint256 bonds, bytes32 tradeRef)
        external
        onlyRole(SETTLEMENT_ROLE)
        whenNotPaused
    {
        _checkTradable(seller, buyer);
        _move(seller, buyer, bonds);
        emit TradeSettled(seller, buyer, bonds, 0, tradeRef);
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
    ///         (держателям не нужно тратить энергию). Замороженные адреса пропускаются.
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
    ///         До полного погашения средства под обязательства вывести нельзя.
    function withdrawExcess(address to) external onlyRole(ADMIN_ROLE) nonReentrant {
        require(to != address(0), "Bond: zero address");
        uint256 reserve = redemptionReserve();
        uint256 liability = redemptionLiability();
        require(reserve > liability, "Bond: no excess");
        uint256 excess = reserve - liability;
        paymentToken.safeTransfer(to, excess);
        emit ExcessWithdrawn(to, excess);
    }

    // =========================================================================
    //  Функции регистратора (ЦД)
    // =========================================================================

    function setWhitelisted(address[] calldata accounts, bool status) external onlyRole(REGISTRAR_ROLE) {
        for (uint256 i = 0; i < accounts.length; i++) {
            require(accounts[i] != address(0), "Bond: zero address");
            whitelisted[accounts[i]] = status;
            emit Whitelisted(accounts[i], status);
        }
    }

    function setFrozen(address account, bool status) external onlyRole(REGISTRAR_ROLE) {
        frozen[account] = status;
        emit Frozen(account, status);
    }

    /// @notice Принудительный перевод: наследование, решение суда, исправление ошибки,
    ///         восстановление доступа при утере ключей. Игнорирует заморозку отправителя
    ///         и дату отсечки; получатель обязан быть в whitelist.
    function forcedTransfer(address from, address to, uint256 bonds, bytes32 reason)
        external
        onlyRole(REGISTRAR_ROLE)
    {
        require(whitelisted[to] && !frozen[to], "Bond: bad recipient");
        _move(from, to, bonds);
        emit ForcedTransfer(from, to, bonds, reason);
    }

    // =========================================================================
    //  Функции эмитента
    // =========================================================================

    function setIsin(string calldata isin_) external onlyRole(ADMIN_ROLE) {
        require(bytes(isin).length == 0, "Bond: ISIN already set");
        require(bytes(isin_).length == 12, "Bond: ISIN must be 12 chars");
        isin = isin_;
        emit IsinSet(isin_);
    }

    function setTreasury(address treasury_) external onlyRole(ADMIN_ROLE) {
        require(treasury_ != address(0), "Bond: zero address");
        treasury = treasury_;
        emit TreasuryChanged(treasury_);
    }

    function setDirectSubscription(bool enabled) external onlyRole(ADMIN_ROLE) {
        directSubscriptionEnabled = enabled;
        emit DirectSubscriptionToggled(enabled);
    }

    /// @notice false — обращение только через расчёты KASE (settleDvP / settleFOP).
    function setFreeTransfers(bool enabled) external onlyRole(ADMIN_ROLE) {
        freeTransfersEnabled = enabled;
        emit FreeTransfersToggled(enabled);
    }

    /// @notice Аннулирование облигаций, выкупленных эмитентом (должны быть на казначействе).
    function cancelTreasuryBonds(uint256 bonds) external onlyRole(ADMIN_ROLE) {
        _burn(treasury, bonds);
        totalCancelled += bonds;
        emit Cancelled(treasury, bonds);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        paused = true;
        emit Paused(true);
    }

    function unpause() external onlyRole(ADMIN_ROLE) {
        paused = false;
        emit Paused(false);
    }

    function grantRole(bytes32 role, address account) external onlyRole(ADMIN_ROLE) {
        require(account != address(0), "Bond: zero address");
        _grant(role, account);
    }

    function revokeRole(bytes32 role, address account) external onlyRole(ADMIN_ROLE) {
        require(!(role == ADMIN_ROLE && account == msg.sender), "Bond: cannot revoke own admin");
        _roles[role][account] = false;
        emit RoleRevoked(role, account, msg.sender);
    }

    /// @notice Возврат случайно отправленных на контракт посторонних токенов.
    ///         Стейблкоин погашения выводится только через withdrawExcess().
    function rescueToken(address token, address to, uint256 amount) external onlyRole(ADMIN_ROLE) nonReentrant {
        require(token != address(paymentToken), "Bond: use withdrawExcess");
        require(token != address(this), "Bond: cannot rescue bonds");
        ITRC20(token).safeTransfer(to, amount);
    }

    // =========================================================================
    //  Внутренние функции
    // =========================================================================

    function _checkTradable(address from, address to) internal view {
        require(!paused, "Bond: paused");
        require(block.timestamp < tradingCutoffDate, "Bond: trading closed (record date)");
        require(from != to, "Bond: self transfer");
        require(whitelisted[from] && whitelisted[to], "Bond: not whitelisted");
        require(!frozen[from] && !frozen[to], "Bond: account frozen");
    }

    function _checkPlacement(address investor, uint256 bonds) internal view {
        require(block.timestamp >= issueDate, "Bond: placement not started");
        require(block.timestamp < placementEndDate, "Bond: placement ended");
        require(bonds > 0, "Bond: zero amount");
        require(whitelisted[investor] && !frozen[investor], "Bond: investor not eligible");
        require(totalSupply + totalRedeemed + totalCancelled + bonds <= maxSupply, "Bond: exceeds issue size");
    }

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

    function _move(address from, address to, uint256 amount) internal {
        require(to != address(0) && to != address(this), "Bond: bad recipient");
        require(amount > 0, "Bond: zero amount");
        uint256 bal = balanceOf[from];
        require(bal >= amount, "Bond: insufficient balance");
        unchecked {
            balanceOf[from] = bal - amount;
        }
        balanceOf[to] += amount;
        if (balanceOf[from] == 0) _removeHolder(from);
        _addHolder(to);
        emit Transfer(from, to, amount);
    }

    function _mint(address to, uint256 amount) internal {
        totalSupply += amount;
        balanceOf[to] += amount;
        _addHolder(to);
        emit Transfer(address(0), to, amount);
    }

    function _burn(address from, uint256 amount) internal {
        require(amount > 0, "Bond: zero amount");
        uint256 bal = balanceOf[from];
        require(bal >= amount, "Bond: insufficient balance");
        unchecked {
            balanceOf[from] = bal - amount;
            totalSupply -= amount;
        }
        if (balanceOf[from] == 0) _removeHolder(from);
        emit Transfer(from, address(0), amount);
    }

    function _addHolder(address a) internal {
        if (_holderIndex[a] == 0) {
            _holders.push(a);
            _holderIndex[a] = _holders.length;
        }
    }

    function _removeHolder(address a) internal {
        uint256 idx = _holderIndex[a];
        if (idx == 0) return;
        uint256 last = _holders.length;
        if (idx != last) {
            address moved = _holders[last - 1];
            _holders[idx - 1] = moved;
            _holderIndex[moved] = idx;
        }
        _holders.pop();
        _holderIndex[a] = 0;
    }

    function _grant(bytes32 role, address account) internal {
        _roles[role][account] = true;
        emit RoleGranted(role, account, msg.sender);
    }
}

// ----------------------------------------------------------------------------
//  Вспомогательные объявления (НЕ деплоить: интерфейс и библиотека без байткода)
// ----------------------------------------------------------------------------

interface ITRC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function decimals() external view returns (uint8);
}

/// @dev Безопасные переводы TRC20. В сети Tron USDT (TRC20) исторически
///      возвращает false/пустой ответ даже при успешном переводе, поэтому
///      результат проверяется по фактическому изменению баланса получателя,
///      а не по возвращаемому значению. Заодно отсекаются токены с комиссией
///      за перевод (fee-on-transfer) — расчёт должен быть точным.
library SafeTRC20 {
    function safeTransfer(ITRC20 token, address to, uint256 amount) internal {
        if (amount == 0) return;
        uint256 before = token.balanceOf(to);
        (bool ok, ) = address(token).call(abi.encodeWithSelector(ITRC20.transfer.selector, to, amount));
        require(ok, "TRC20: transfer reverted");
        require(token.balanceOf(to) - before == amount, "TRC20: transfer not received");
    }

    function safeTransferFrom(ITRC20 token, address from, address to, uint256 amount) internal {
        if (amount == 0) return;
        require(from != to, "TRC20: self transfer");
        uint256 before = token.balanceOf(to);
        (bool ok, ) = address(token).call(
            abi.encodeWithSelector(ITRC20.transferFrom.selector, from, to, amount)
        );
        require(ok, "TRC20: transferFrom reverted");
        require(token.balanceOf(to) - before == amount, "TRC20: transferFrom not received");
    }
}
