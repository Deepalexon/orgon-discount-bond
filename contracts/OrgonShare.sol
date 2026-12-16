// SPDX-License-Identifier: MIT
pragma solidity >=0.8.18 <0.9.0;

import "./ORC200R.sol";

/*
 * ============================================================================
 *  OrgonShare — токенизированная акция (простая, именная).
 *  Стандарт: oRC-200R, профиль oRC-200R-EQ, версия 1 (standard() = "oRC-200R-EQ/1").
 *  Сеть: Orgon (TVM-совместимая, форк Tron). Компилятор: tron-solc 0.8.18, оптимизатор 200.
 *
 *  РАЗВЁРТЫВАТЬ: OrgonShare (ORC200R — абстрактное ядро, ITRC20 и SafeTRC20 байткода не имеют).
 * ============================================================================
 *
 *  Акции.
 *    - maxSupply — число объявленных акций. Эмитент размещает их в любое время, пока
 *      размещённые + аннулированные не превысят объявленные (функции ядра placeTo, placeDvP).
 *      Цену размещения задают эмитент или биржа; контракт её не ограничивает.
 *    - Срока погашения и закрытия торгов нет.
 *    - Выкупленные акции лежат на казначействе; cancelTreasuryShares аннулирует их.
 *
 *  Снимки реестра. При каждом изменении баланса контракт сохраняет прежний баланс
 *  с моментом изменения (_beforeBalanceChange). balanceOfAt(адрес, t) — сколько акций было
 *  у адреса непосредственно перед моментом t. Это реестр для собраний и для дивидендов.
 *
 *  Дивиденды.
 *    - declareDividend(на акцию, дата фиксации, дата выплаты). Дата фиксации — в будущем
 *      и не раньше предыдущей.
 *    - Дивиденд получают держатели на момент фиксации. Акции на казначействе (адрес
 *      казначейства в момент объявления) в дивидендах не участвуют.
 *    - После даты фиксации сумма известна: (акции в обращении − акции казначейства) × на акцию.
 *      fundDividend вносит недостающую сумму.
 *    - С даты выплаты держатель получает дивиденд сам (claimDividend) или регистратор
 *      рассылает пакетом (payDividendBatch). Невостребованные дивиденды хранятся бессрочно,
 *      эмитент их вывести не может.
 * ============================================================================
 */

contract OrgonShare is ORC200R {
    using SafeTRC20 for ITRC20;

    /// @dev Идентификатор интерфейса профиля oRC-200R-EQ (XOR селекторов 17 функций профиля).
    bytes4 internal constant IID_ORC200R_EQ = 0x85d4218d;

    // =========================================================================
    //  Снимки балансов
    // =========================================================================
    struct Checkpoint {
        uint64 time;          // момент изменения баланса
        uint192 balanceBefore; // баланс непосредственно перед этим моментом
    }
    mapping(address => Checkpoint[]) private _checkpoints;
    address[] private _accounts;                                // все адреса, у которых когда-либо менялся баланс

    // =========================================================================
    //  Дивиденды
    // =========================================================================
    struct Dividend {
        uint256 perShare;     // на одну акцию, в ед. стейблкоина
        uint64 recordDate;    // дата фиксации реестра
        uint64 payDate;       // дата начала выплаты
        address treasury;     // казначейство на момент объявления (не участвует)
        bool synced;          // зафиксировано число участвующих акций
        uint256 eligibleShares; // акции, участвующие в дивиденде (после фиксации)
        uint256 funded;       // внесено эмитентом
        uint256 paid;         // выплачено держателям
    }
    Dividend[] private _dividends;
    uint256 private _nextSync;                                  // первый дивиденд с незафиксированным числом акций
    mapping(uint256 => mapping(address => bool)) public dividendPaid;

    uint256 public totalCancelled;                              // аннулировано выкупленных акций

    event DividendDeclared(uint256 indexed id, uint256 perShare, uint256 recordDate, uint256 payDate);
    event DividendFunded(uint256 indexed id, address indexed from, uint256 amount);
    event DividendPaid(uint256 indexed id, address indexed holder, address indexed payee, uint256 shares, uint256 amount, bytes32 reason);
    event Cancelled(address indexed from, uint256 shares);
    event ExcessWithdrawn(address indexed to, uint256 amount);

    // =========================================================================
    //  Конструктор
    // =========================================================================
    struct Terms {
        string name;          // напр. "XYZ JSC common shares"
        string symbol;        // напр. "XYZ"
        address paymentToken; // стейблкоин для дивидендов и расчётов
        uint256 maxSupply;    // объявленные акции, шт.
    }

    /// @notice Все роли и казначейство получает адрес, с которого развёрнут контракт.
    constructor(Terms memory t) ORC200R(_validated(t).name, t.symbol, t.paymentToken, t.maxSupply) {}

    function _validated(Terms memory t) private view returns (Terms memory) {
        require(t.paymentToken.code.length > 0, "Share: payment token is not a contract");
        require(t.maxSupply > 0 && t.maxSupply <= type(uint128).max, "Share: bad authorized shares");
        return t;
    }

    // =========================================================================
    //  Обнаружение типа токена
    // =========================================================================

    function supportsInterface(bytes4 interfaceId) public view override returns (bool) {
        return interfaceId == IID_ORC200R_EQ || super.supportsInterface(interfaceId);
    }

    function standard() external pure override returns (string memory) {
        return "oRC-200R-EQ/1";
    }

    // =========================================================================
    //  Реестр на дату
    // =========================================================================

    /// @notice Сколько акций было у адреса непосредственно перед моментом `timestamp`.
    function balanceOfAt(address account, uint256 timestamp) public view returns (uint256) {
        Checkpoint[] storage cps = _checkpoints[account];
        uint256 lo = 0;
        uint256 hi = cps.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (cps[mid].time >= timestamp) hi = mid;
            else lo = mid + 1;
        }
        return lo == cps.length ? balanceOf[account] : cps[lo].balanceBefore;
    }

    /// @notice Все адреса, у которых когда-либо были акции (в порядке появления).
    ///         Для пакетной выплаты дивиденда: в него входят и продавшие акции после даты фиксации.
    function accountsCount() external view returns (uint256) {
        return _accounts.length;
    }

    function accountAt(uint256 index) external view returns (address) {
        return _accounts[index];
    }

    /// @notice Акции в обращении без казначейства — участвуют в дивидендах и голосовании.
    function outstandingShares() external view returns (uint256) {
        return totalSupply - balanceOf[treasury];
    }

    // =========================================================================
    //  Дивиденды
    // =========================================================================

    function dividendCount() external view returns (uint256) {
        return _dividends.length;
    }

    /// @notice Параметры и состояние дивиденда. eligibleShares и totalAmount известны после даты фиксации.
    function dividendInfo(uint256 id)
        external
        view
        returns (
            uint256 perShare,
            uint256 recordDate,
            uint256 payDate,
            uint256 eligibleShares,
            uint256 totalAmount,
            uint256 funded,
            uint256 paid
        )
    {
        Dividend storage d = _dividend(id);
        eligibleShares = _eligible(id);
        return (d.perShare, d.recordDate, d.payDate, eligibleShares, eligibleShares * d.perShare, d.funded, d.paid);
    }

    /// @notice Объявление дивиденда. Дата фиксации — в будущем и не раньше предыдущей.
    function declareDividend(uint256 perShare, uint256 recordDate, uint256 payDate)
        external
        onlyRole(ADMIN_ROLE)
        returns (uint256 id)
    {
        require(perShare > 0 && perShare <= type(uint128).max, "Share: bad dividend amount");
        require(recordDate > block.timestamp && recordDate <= type(uint64).max, "Share: record date must be in the future");
        uint256 n = _dividends.length;
        require(n == 0 || recordDate >= _dividends[n - 1].recordDate, "Share: record date before previous");
        require(payDate >= recordDate && payDate <= type(uint64).max, "Share: pay date before record date");
        _syncDividends();
        _dividends.push(Dividend(perShare, uint64(recordDate), uint64(payDate), treasury, false, 0, 0, 0));
        id = n;
        emit DividendDeclared(id, perShare, recordDate, payDate);
    }

    /// @notice Вносит недостающую сумму дивиденда (после даты фиксации). Предварительно approve.
    function fundDividend(uint256 id) external nonReentrant returns (uint256 amount) {
        Dividend storage d = _dividend(id);
        require(block.timestamp >= d.recordDate, "Share: record date not reached");
        uint256 total = _eligible(id) * d.perShare;
        require(total > d.funded, "Share: dividend fully funded");
        amount = total - d.funded;
        paymentToken.safeTransferFrom(msg.sender, address(this), amount);
        d.funded = total;
        emit DividendFunded(id, msg.sender, amount);
    }

    /// @notice Сколько причитается адресу по дивиденду (0 — уже выплачено или не участвует).
    function dividendDue(uint256 id, address account) public view returns (uint256) {
        Dividend storage d = _dividend(id);
        if (block.timestamp < d.recordDate || dividendPaid[id][account] || account == d.treasury) return 0;
        return balanceOfAt(account, d.recordDate) * d.perShare;
    }

    /// @notice Держатель получает свой дивиденд (с даты выплаты). Не блокируется паузой.
    function claimDividend(uint256 id) external nonReentrant returns (uint256 amount) {
        require(!frozen[msg.sender], "Share: account frozen");
        amount = _payDividend(id, msg.sender, msg.sender, bytes32(0));
        require(amount > 0, "Share: nothing to pay");
    }

    /// @notice Пакетная выплата дивиденда регистратором. Арестованные, получившие и пустые пропускаются.
    function payDividendBatch(uint256 id, address[] calldata holders) external onlyRole(REGISTRAR_ROLE) nonReentrant {
        for (uint256 i = 0; i < holders.length; i++) {
            if (frozen[holders[i]]) continue;
            _payDividend(id, holders[i], holders[i], bytes32(0));
        }
    }

    /// @notice Выплата дивиденда арестованного адреса по решению суда / ЦД на указанный адрес.
    function payDividendFrozenTo(uint256 id, address holder, address payee, bytes32 reason)
        external
        onlyRole(REGISTRAR_ROLE)
        nonReentrant
    {
        require(frozen[holder], "Share: not frozen");
        require(payee != address(0), "Share: zero payee");
        require(_payDividend(id, holder, payee, reason) > 0, "Share: nothing to pay");
    }

    /// @notice Внесено и ещё не выплачено по всем дивидендам — неприкосновенный резерв.
    function dividendReserve() public view returns (uint256 reserved) {
        for (uint256 i = 0; i < _dividends.length; i++) reserved += _dividends[i].funded - _dividends[i].paid;
    }

    /// @notice Вывод стейблкоина сверх резерва дивидендов (например, присланного по ошибке).
    function withdrawExcess(address to) external onlyRole(ADMIN_ROLE) nonReentrant {
        require(to != address(0), "Share: zero address");
        uint256 bal = paymentToken.balanceOf(address(this));
        uint256 reserved = dividendReserve();
        require(bal > reserved, "Share: no excess");
        paymentToken.safeTransfer(to, bal - reserved);
        emit ExcessWithdrawn(to, bal - reserved);
    }

    /// @notice Аннулирование выкупленных акций (должны быть на казначействе). Повторно не размещаются.
    function cancelTreasuryShares(uint256 shares) external onlyRole(ADMIN_ROLE) {
        _burn(treasury, shares);
        totalCancelled += shares;
        emit Cancelled(treasury, shares);
    }

    // =========================================================================
    //  Хуки ядра
    // =========================================================================

    function _checkPlacementWindow() internal view override {}

    function _tradingClosed() internal pure override returns (bool) {
        return false;
    }

    function _checkPlacementPayment(uint256, uint256) internal view override {}

    function _retiredSupply() internal view override returns (uint256) {
        return totalCancelled;
    }

    /// @dev До изменения баланса: фиксирует число акций для наступивших дат фиксации
    ///      и сохраняет прежний баланс адреса в истории.
    function _beforeBalanceChange(address account) internal override {
        _syncDividends();
        Checkpoint[] storage cps = _checkpoints[account];
        uint256 n = cps.length;
        if (n == 0) _accounts.push(account);
        if (n == 0 || cps[n - 1].time != block.timestamp) {
            cps.push(Checkpoint(uint64(block.timestamp), uint192(balanceOf[account])));
        }
    }

    // =========================================================================
    //  Внутренние функции
    // =========================================================================

    function _dividend(uint256 id) private view returns (Dividend storage) {
        require(id < _dividends.length, "Share: no such dividend");
        return _dividends[id];
    }

    /// @dev Число участвующих акций: после фиксации — зафиксированное; если с даты фиксации
    ///      балансы не менялись, то текущее (оно равно числу на дату фиксации).
    function _eligible(uint256 id) private view returns (uint256) {
        Dividend storage d = _dividends[id];
        if (d.synced) return d.eligibleShares;
        if (block.timestamp < d.recordDate) return 0;
        return totalSupply - balanceOfAt(d.treasury, d.recordDate);
    }

    function _syncDividends() private {
        uint256 i = _nextSync;
        uint256 n = _dividends.length;
        while (i < n && _dividends[i].recordDate <= block.timestamp) {
            Dividend storage d = _dividends[i];
            d.eligibleShares = totalSupply - balanceOfAt(d.treasury, d.recordDate);
            d.synced = true;
            i++;
        }
        _nextSync = i;
    }

    function _payDividend(uint256 id, address holder, address payee, bytes32 reason) private returns (uint256 amount) {
        Dividend storage d = _dividend(id);
        require(block.timestamp >= d.payDate, "Share: pay date not reached");
        amount = dividendDue(id, holder);
        if (amount == 0) return 0;
        require(d.funded - d.paid >= amount, "Share: dividend not funded");
        dividendPaid[id][holder] = true;
        d.paid += amount;
        paymentToken.safeTransfer(payee, amount);
        emit DividendPaid(id, holder, payee, amount / d.perShare, amount, reason);
    }
}
