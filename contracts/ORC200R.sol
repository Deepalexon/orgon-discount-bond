// SPDX-License-Identifier: MIT
pragma solidity >=0.8.18 <0.9.0;

/*
 * ============================================================================
 *  ORC200R — ядро стандарта oRC-200R (Orgon Regulated): токен ценной бумаги,
 *  совместимый с oRC-20, с правилами регулируемого обращения.
 *  Спецификация: OIP-1 «oRC-200R — стандарт регулируемого токена Orgon».
 *
 *  Абстрактный контракт: развёртываются только профили (oRC-200R-DB и др.).
 *
 *  Ядро даёт:
 *    - oRC-20: name, symbol, decimals = 0, totalSupply, balanceOf, transfer,
 *      transferFrom, approve, allowance;
 *    - роли ADMIN / REGISTRAR / SETTLEMENT / PAUSER;
 *    - белый список, аресты, принудительный перевод, пауза, режим свободных
 *      переводов;
 *    - размещение регистратором и с оплатой (DvP), расчёты сделок биржи DvP/FOP;
 *    - реестр держателей, ISIN, казначейство, стейблкоин расчётов;
 *    - supportsInterface (ERC-165) и standard().
 *
 *  Профиль подключает свою экономику через внутренние хуки:
 *    _checkPlacementWindow, _tradingClosed, _checkPlacementPayment, _retiredSupply,
 *    _beforeBalanceChange (необязательный: учёт выплат по балансам, профиль CB).
 *
 *  Сеть: Orgon (TVM, java-tron 4.7.8). Компилятор: tron-solc 0.8.18, оптимизатор 200
 *  (или новее с evmVersion "shanghai": опкодов Cancun в TVM Orgon нет).
 * ============================================================================
 */

abstract contract ORC200R {
    using SafeTRC20 for ITRC20;

    // =========================================================================
    //  Идентификаторы интерфейсов (XOR селекторов функций интерфейса)
    // =========================================================================
    bytes4 internal constant IID_ERC165 = 0x01ffc9a7;   // supportsInterface(bytes4)
    bytes4 internal constant IID_ORC20 = 0x36372b07;    // 6 функций oRC-20 (как ERC-20)
    bytes4 internal constant IID_ORC200R = 0x2a2e6d37;  // 28 функций ядра oRC-200R

    // =========================================================================
    //  oRC-20 (1 токен = 1 бумага, decimals = 0)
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
    //  Реквизиты выпуска
    // =========================================================================
    ITRC20 public immutable paymentToken;            // oRC-20 стейблкоин расчётов
    uint8 public immutable paymentDecimals;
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
    //  Состояние обращения
    // =========================================================================
    mapping(address => bool) public whitelisted;     // прошёл KYC у брокера / ЦД
    mapping(address => bool) public frozen;          // арест / блокировка
    bool public paused;
    bool public freeTransfersEnabled;                // переводы между кошельками вне биржи

    // Реестр держателей (для сверки с реестром ЦД и пакетных выплат)
    address[] private _holders;
    mapping(address => uint256) private _holderIndex; // index + 1; 0 = нет в реестре

    uint256 private _lock = 1;

    // =========================================================================
    //  События ядра
    // =========================================================================
    event Whitelisted(address indexed account, bool status);
    event Frozen(address indexed account, bool status);
    event Paused(bool status);
    event IsinSet(string isin);
    event TreasuryChanged(address indexed treasury);
    event FreeTransfersToggled(bool enabled);
    event Placed(address indexed investor, uint256 bonds, uint256 paid, uint8 channel); // 0 подписка, 1 регистратор, 2 DvP биржи
    event TradeSettled(address indexed seller, address indexed buyer, uint256 bonds, uint256 payment, bytes32 indexed tradeRef);
    event ForcedTransfer(address indexed from, address indexed to, uint256 bonds, bytes32 indexed reason);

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
    /// @notice Все роли и казначейство получает адрес, с которого развёрнут контракт.
    ///         Профиль проверяет свои условия выпуска до вызова этого конструктора.
    constructor(string memory name_, string memory symbol_, address paymentToken_, uint256 maxSupply_) {
        name = name_;
        symbol = symbol_;
        paymentToken = ITRC20(paymentToken_);
        paymentDecimals = ITRC20(paymentToken_).decimals();
        maxSupply = maxSupply_;
        treasury = msg.sender;

        _grant(ADMIN_ROLE, msg.sender);
        _grant(PAUSER_ROLE, msg.sender);
        _grant(REGISTRAR_ROLE, msg.sender);
        _grant(SETTLEMENT_ROLE, msg.sender);

        freeTransfersEnabled = true;
    }

    // =========================================================================
    //  Обнаружение типа токена
    // =========================================================================

    /// @notice ERC-165: true для ERC-165, oRC-20, ядра oRC-200R и интерфейса профиля.
    function supportsInterface(bytes4 interfaceId) public view virtual returns (bool) {
        return interfaceId == IID_ERC165 || interfaceId == IID_ORC20 || interfaceId == IID_ORC200R;
    }

    /// @notice Название стандарта и версии профиля, напр. "oRC-200R-DB/1". Для показа людям;
    ///         тип токена определяется по supportsInterface.
    function standard() external pure virtual returns (string memory);

    // =========================================================================
    //  Чтение
    // =========================================================================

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
    //  oRC-20: переводы с ограничениями ценной бумаги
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

    /// @notice Проверка, пройдёт ли перевод (для брокеров и биржи до отправки транзакции).
    ///         0 = пройдёт; 1 пауза; 2 торги закрыты; 3 не в белом списке; 4 арест;
    ///         5 недостаточно бумаг; 6 недопустимый получатель. Профили — коды от 16.
    function canTransfer(address from, address to, uint256 amount) external view returns (uint8) {
        if (paused) return 1;
        if (_tradingClosed()) return 2;
        if (!whitelisted[from] || !whitelisted[to]) return 3;
        if (frozen[from] || frozen[to]) return 4;
        if (balanceOf[from] < amount) return 5;
        if (from == to || to == address(0) || to == address(this)) return 6;
        return 0;
    }

    // =========================================================================
    //  Размещение
    // =========================================================================

    /// @notice Зачисление бумаг регистратором после расчётов вне цепи.
    function placeTo(address investor, uint256 bonds) external onlyRole(REGISTRAR_ROLE) whenNotPaused {
        _checkPlacement(investor, bonds);
        _mint(investor, bonds);
        emit Placed(investor, bonds, 0, 1);
    }

    /// @notice Размещение на аукционе биржи с расчётами DvP в стейблкоине:
    ///         атомарно списывает `payment` с инвестора на казначейство и зачисляет бумаги.
    function placeDvP(address investor, uint256 bonds, uint256 payment)
        external
        onlyRole(SETTLEMENT_ROLE)
        whenNotPaused
        nonReentrant
    {
        _checkPlacement(investor, bonds);
        _checkPlacementPayment(bonds, payment);
        paymentToken.safeTransferFrom(investor, treasury, payment);
        _mint(investor, bonds);
        emit Placed(investor, bonds, payment, 2);
    }

    // =========================================================================
    //  Вторичные торги: расчёты биржи
    // =========================================================================

    /// @notice Расчёт сделки «поставка против платежа»: бумаги seller → buyer,
    ///         стейблкоин buyer → seller, атомарно. Покупатель заранее даёт approve.
    /// @param tradeRef Номер сделки в торговой системе биржи (для сверки).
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

    /// @notice Расчёт сделки, оплата по которой прошла вне цепи (фиат через клиринг).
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
    ///         утеря ключей. Игнорирует арест отправителя, паузу и закрытие торгов;
    ///         получатель обязан быть в белом списке и не арестован.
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

    /// @notice false — обращение только через расчёты биржи (settleDvP / settleFOP).
    function setFreeTransfers(bool enabled) external onlyRole(ADMIN_ROLE) {
        freeTransfersEnabled = enabled;
        emit FreeTransfersToggled(enabled);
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
    ///         Стейблкоин расчётов так вывести нельзя.
    function rescueToken(address token, address to, uint256 amount) external onlyRole(ADMIN_ROLE) nonReentrant {
        require(token != address(paymentToken), "Bond: use withdrawExcess");
        require(token != address(this), "Bond: cannot rescue bonds");
        ITRC20(token).safeTransfer(to, amount);
    }

    // =========================================================================
    //  Хуки профиля
    // =========================================================================

    /// @dev Открыто ли окно первичного размещения (revert с причиной, если нет).
    function _checkPlacementWindow() internal view virtual;

    /// @dev Закрыты ли торги (наступила дата фиксации реестра).
    function _tradingClosed() internal view virtual returns (bool);

    /// @dev Проверка суммы оплаты при размещении с DvP (revert с причиной, если нельзя).
    function _checkPlacementPayment(uint256 bonds, uint256 payment) internal view virtual;

    /// @dev Сколько бумаг выбыло из обращения (погашено, аннулировано) и не может быть выпущено снова.
    function _retiredSupply() internal view virtual returns (uint256);

    /// @dev Вызывается до изменения баланса `account` (перевод, выпуск, погашение, аннулирование).
    ///      По умолчанию ничего не делает.
    function _beforeBalanceChange(address account) internal virtual {}

    // =========================================================================
    //  Внутренние функции
    // =========================================================================

    function _checkTradable(address from, address to) internal view {
        require(!paused, "Bond: paused");
        require(!_tradingClosed(), "Bond: trading closed (record date)");
        require(from != to, "Bond: self transfer");
        require(whitelisted[from] && whitelisted[to], "Bond: not whitelisted");
        require(!frozen[from] && !frozen[to], "Bond: account frozen");
    }

    function _checkPlacement(address investor, uint256 bonds) internal view {
        _checkPlacementWindow();
        require(bonds > 0, "Bond: zero amount");
        require(whitelisted[investor] && !frozen[investor], "Bond: investor not eligible");
        require(totalSupply + _retiredSupply() + bonds <= maxSupply, "Bond: exceeds issue size");
    }

    function _move(address from, address to, uint256 amount) internal {
        require(to != address(0) && to != address(this), "Bond: bad recipient");
        require(amount > 0, "Bond: zero amount");
        uint256 bal = balanceOf[from];
        require(bal >= amount, "Bond: insufficient balance");
        _beforeBalanceChange(from);
        _beforeBalanceChange(to);
        unchecked {
            balanceOf[from] = bal - amount;
        }
        balanceOf[to] += amount;
        if (balanceOf[from] == 0) _removeHolder(from);
        _addHolder(to);
        emit Transfer(from, to, amount);
    }

    function _mint(address to, uint256 amount) internal {
        _beforeBalanceChange(to);
        totalSupply += amount;
        balanceOf[to] += amount;
        _addHolder(to);
        emit Transfer(address(0), to, amount);
    }

    function _burn(address from, uint256 amount) internal {
        require(amount > 0, "Bond: zero amount");
        uint256 bal = balanceOf[from];
        require(bal >= amount, "Bond: insufficient balance");
        _beforeBalanceChange(from);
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
//  Вспомогательные объявления (не развёртываются: интерфейс и библиотека)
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
