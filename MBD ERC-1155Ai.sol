// SPDX-License-Identifier: AGPL
pragma solidity ^0.8.20;
/**
 *
 *    ██████╗ █████╗ ██████╗ ████████╗ █████╗ ██╗███╗   ██╗
 *   ██╔════╝██╔══██╗██╔══██╗╚══██╔══╝██╔══██╗██║████╗  ██║
 *   ██║     ███████║██████╔╝   ██║   ███████║██║██╔██╗ ██║
 *   ██║     ██╔══██║██╔═══╝    ██║   ██╔══██║██║██║╚██╗██║
 *   ╚██████╗██║  ██║██║        ██║   ██║  ██║██║██║ ╚████║
 *    ╚═════╝╚═╝  ╚═╝╚═╝        ╚═╝   ╚═╝  ╚═╝╚═╝╚═╝  ╚═══╝
 *
 *   ███████╗    ██╗  ██╗ █████╗ ██████╗ ██╗      ██████╗  ██████╗██╗  ██╗
 *   ██╔════╝    ██║  ██║██╔══██╗██╔══██╗██║     ██╔═══██╗██╔════╝██║ ██╔╝
 *   █████╗      ███████║███████║██████╔╝██║     ██║   ██║██║     █████╔╝
 *   ██╔══╝      ██╔══██║██╔══██║██╔══██╗██║     ██║   ██║██║     ██╔═██╗
 *   ██║         ██║  ██║██║  ██║██║  ██║███████╗╚██████╔╝╚██████╗██║  ██╗
 *   ╚═╝         ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝  ╚═╝╚══════╝ ╚═════╝  ╚═════╝╚═╝  ╚═╝
 *
 *   ⚓ Sailing the blockchain seas ⚓
 *
 */


import "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import "@openzeppelin/contracts/token/ERC1155/extensions/ERC1155Burnable.sol";
import "@openzeppelin/contracts/token/ERC1155/extensions/ERC1155Supply.sol";
import "@openzeppelin/contracts/token/ERC1155/extensions/ERC1155URIStorage.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/math/SignedMath.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@chainlink/contracts/src/v0.8/interfaces/AggregatorV3Interface.sol";
import "./AccessControlledAggregatorInterface.sol";

contract GoldBackedNFT is
    ERC1155,
    ERC1155Burnable,
    ERC1155Supply,
    ERC1155URIStorage,
    AccessControl,
    Pausable,
    ReentrancyGuard
{
    using SignedMath for int256;

    // ============ ROLES ============
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant ORACLE_ADMIN_ROLE = keccak256("ORACLE_ADMIN_ROLE");
    bytes32 public constant PRICE_SETTER_ROLE = keccak256("PRICE_SETTER_ROLE");
    bytes32 public constant TREASURY_ADMIN_ROLE = keccak256("TREASURY_ADMIN_ROLE");
    bytes32 public constant TIMELOCK_ADMIN_ROLE = keccak256("TIMELOCK_ADMIN_ROLE");
    bytes32 public constant RESCUER_ROLE = keccak256("RESCUER_ROLE");

    // ============ CONSTANTS ============
    uint256 public constant MAX_FEE_BASIS_POINTS = 5000; // 50%
    uint256 private constant GRAMS_PER_OUNCE = 31103500; // Scaled by 1e5
    uint256 public constant MAX_PAUSE_DURATION = 7 days;
    uint256 public constant MIN_FEE_BASIS_POINTS = 10; // 0.1%
    uint256 public constant MAX_ORACLE_DEVIATION_BPS = 500; // 5%
    uint256 public constant TIMELOCK_DURATION = 2 days;

    // ============ GOLD ORACLE ============
    AggregatorV3Interface public goldPriceOracle;
    AggregatorV3Interface public secondaryOracle;
    uint256 public manualGoldPrice;
    uint256 public lastOracleUpdate;
    uint256 public oracleStaleThreshold = 1 hours;
    bool public useManualPrice;
    int256 public lastOraclePrice;

    // ============ MARKUP ============
    uint256 public markupBasisPoints;
    bool public markupEnabled = true;
    mapping(uint256 => uint256) public tokenMarkupOverride;

    // ============ TIMELOCKS ============
    struct TimelockEntry {
        bytes32 parameter;
        uint256 newValue;
        uint256 executeTime;
        bool executed;
    }

    mapping(bytes32 => TimelockEntry) private _timelocks;

    // ============ TOKEN METADATA ============
    struct TokenConfig {
        uint256 goldGrams;
        uint256 maxSupply;
        uint256 mintPrice;
        bool transferrable;
        bool burnable;
        bool exists;
        string name;
        string description;
    }

    mapping(uint256 => TokenConfig) public tokenConfigs;

    // ============ ROYALTIES ============
    struct RoyaltyInfo {
        address receiver;
        uint96 royaltyFraction;
    }

    RoyaltyInfo private _defaultRoyalty;
    mapping(uint256 => RoyaltyInfo) private _tokenRoyalties;

    // ============ REDEMPTION ============
    mapping(uint256 => bool) public redemptionEnabled;
    mapping(uint256 => mapping(address => bool)) public hasRedeemed;
    address public redemptionTreasury;
    mapping(uint256 => mapping(address => uint256)) public redemptionRequests;

    // ============ PAUSE CONTROL ============
    uint256 public pausedAt;
    uint256 public unpauseTime;

    // ============ ERRORS ============
    error TokenTypeNotExists(uint256 tokenId);
    error MaxSupplyExceeded(uint256 tokenId, uint256 requested, uint256 available);
    error InsufficientPayment(uint256 required, uint256 provided);
    error TransferNotAllowed(uint256 tokenId);
    error BurnNotAllowed(uint256 tokenId);
    error OracleStale(uint256 lastUpdate, uint256 threshold);
    error InvalidOraclePrice();
    error InvalidOracleRound();
    error OracleDeviationExceeded(int256 currentPrice, int256 newPrice, uint256 maxDeviation);
    error RedemptionNotEnabled(uint256 tokenId);
    error AlreadyRedeemed(uint256 tokenId, address holder);
    error ZeroAddress();
    error InvalidRoyalty();
    error InvalidFeePercentage(uint256 provided, uint256 max);
    error ZeroTreasury();
    error PauseDurationExceeded();
    error DirectTransferNotAllowed();
    error ArrayLengthMismatch();
    error InsufficientBalance(uint256 required, uint256 available);
    error TransferFailed(string reason);
    error TokenTypeAlreadyExists(uint256 tokenId);
    error ERC20RescueFailed();
    error TimelockExists(bytes32 parameter);
    error TimelockNotExecuted(bytes32 parameter);
    error TimelockNotReady(uint256 readyTime, uint256 currentTime);
    error RedemptionNotRequested(uint256 tokenId, address holder);

    // ============ EVENTS ============
    event TokenTypeCreated(uint256 indexed tokenId, string name, uint256 goldGrams, uint256 maxSupply);
    event TokenConfigUpdated(uint256 indexed tokenId, uint256 mintPrice, bool transferrable, bool burnable);
    event GoldPriceUpdated(uint256 price, bool fromOracle, uint256 timestamp);
    event OracleUpdated(address indexed oldOracle, address indexed newOracle);
    event SecondaryOracleUpdated(address indexed oldOracle, address indexed newOracle);
    event TokenMinted(address indexed to, uint256 indexed tokenId, uint256 amount, uint256 totalCost);
    event GoldRedeemed(address indexed holder, uint256 indexed tokenId, uint256 amount, uint256 goldValue);
    event RedemptionRequested(address indexed holder, uint256 indexed tokenId, uint256 amount);
    event RedemptionProcessed(address indexed holder, uint256 indexed tokenId, uint256 amount);
    event MarkupUpdated(uint256 oldMarkup, uint256 newMarkup);
    event TokenMarkupOverrideSet(uint256 indexed tokenId, uint256 markupBasisPoints);
    event BaseURIUpdated(string newURI);
    event TokenURIUpdated(uint256 indexed tokenId, string newURI);
    event TimelockCreated(bytes32 indexed parameter, uint256 newValue, uint256 executeTime);
    event TimelockExecuted(bytes32 indexed parameter, uint256 newValue);
    event TimelockCancelled(bytes32 indexed parameter);
    event FeeCollectorUpdated(address indexed oldTreasury, address indexed newTreasury);

    // ============ CONSTRUCTOR ============
    constructor(
        string memory baseURI,
        address _goldOracle,
        address _secondaryOracle,
        address _royaltyReceiver,
        uint96 _royaltyFraction,
        address _redemptionTreasury,
        uint256 _markupBasisPoints
    ) ERC1155(baseURI) {
        if (_redemptionTreasury == address(0)) revert ZeroAddress();

        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(MINTER_ROLE, msg.sender);
        _grantRole(PAUSER_ROLE, msg.sender);
        _grantRole(ORACLE_ADMIN_ROLE, msg.sender);
        _grantRole(PRICE_SETTER_ROLE, msg.sender);
        _grantRole(TREASURY_ADMIN_ROLE, msg.sender);
        _grantRole(TIMELOCK_ADMIN_ROLE, msg.sender);
        _grantRole(RESCUER_ROLE, msg.sender);

        if (_goldOracle != address(0)) {
            goldPriceOracle = AggregatorV3Interface(_goldOracle);
        }

        if (_secondaryOracle != address(0)) {
            secondaryOracle = AggregatorV3Interface(_secondaryOracle);
        }

        if (_royaltyReceiver != address(0)) {
            _setDefaultRoyalty(_royaltyReceiver, _royaltyFraction);
        }

        redemptionTreasury = _redemptionTreasury;

        if (_markupBasisPoints > MAX_FEE_BASIS_POINTS || _markupBasisPoints < MIN_FEE_BASIS_POINTS)
            revert InvalidFeePercentage(_markupBasisPoints, MAX_FEE_BASIS_POINTS);

        markupBasisPoints = _markupBasisPoints;
    }

    // ============ MODIFIERS ============
    modifier checkPauseDuration() {
        if (paused() && block.timestamp - pausedAt > MAX_PAUSE_DURATION) {
            revert PauseDurationExceeded();
        }
        _;
    }

    modifier onlyTimelockAdmin() {
        _checkRole(TIMELOCK_ADMIN_ROLE, _msgSender());
        _;
    }

    // ============ TIMELOCK FUNCTIONS ============
    function _createTimelock(bytes32 parameter, uint256 newValue) internal {
        if (_timelocks[parameter].executeTime != 0 && !_timelocks[parameter].executed) revert TimelockExists(parameter);

        uint256 executeTime = block.timestamp + TIMELOCK_DURATION;
        _timelocks[parameter] = TimelockEntry({
            parameter: parameter,
            newValue: newValue,
            executeTime: executeTime,
            executed: false
        });

        emit TimelockCreated(parameter, newValue, executeTime);
    }

    function executeTimelock(bytes32 parameter) external onlyTimelockAdmin {
        TimelockEntry storage entry = _timelocks[parameter];
        if (entry.executeTime == 0 || entry.executed) revert TimelockNotExecuted(parameter);
        if (block.timestamp < entry.executeTime) revert TimelockNotReady(entry.executeTime, block.timestamp);

        if (parameter == keccak256("goldPriceOracle")) {
            address newOracle = address(uint160(entry.newValue));
            address oldOracle = address(goldPriceOracle);
            goldPriceOracle = AggregatorV3Interface(newOracle);
            emit OracleUpdated(oldOracle, newOracle);
        }
        else if (parameter == keccak256("secondaryOracle")) {
            address newOracle = address(uint160(entry.newValue));
            address oldOracle = address(secondaryOracle);
            secondaryOracle = AggregatorV3Interface(newOracle);
            emit SecondaryOracleUpdated(oldOracle, newOracle);
        }
        else if (parameter == keccak256("markupBasisPoints")) {
            uint256 oldMarkup = markupBasisPoints;
            markupBasisPoints = entry.newValue;
            emit MarkupUpdated(oldMarkup, entry.newValue);
        }
        else if (parameter == keccak256("redemptionTreasury")) {
            address oldTreasury = redemptionTreasury;
            redemptionTreasury = address(uint160(entry.newValue));
            emit FeeCollectorUpdated(oldTreasury, redemptionTreasury);
        }

        entry.executed = true;
        emit TimelockExecuted(parameter, entry.newValue);
    }

    function cancelTimelock(bytes32 parameter) external onlyTimelockAdmin {
        TimelockEntry storage entry = _timelocks[parameter];
        if (entry.executeTime == 0 || entry.executed) revert TimelockNotExecuted(parameter);

        delete _timelocks[parameter];
        emit TimelockCancelled(parameter);
    }

    // ============ MARKUP MANAGEMENT ============
    function setMarkup(uint256 _markupBasisPoints) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_markupBasisPoints > MAX_FEE_BASIS_POINTS || _markupBasisPoints < MIN_FEE_BASIS_POINTS)
            revert InvalidFeePercentage(_markupBasisPoints, MAX_FEE_BASIS_POINTS);

        bytes32 parameter = keccak256("markupBasisPoints");
        _createTimelock(parameter, _markupBasisPoints);
    }

    function setTokenMarkupOverride(uint256 tokenId, uint256 _markupBasisPoints) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_markupBasisPoints > MAX_FEE_BASIS_POINTS) revert InvalidFeePercentage(_markupBasisPoints, MAX_FEE_BASIS_POINTS);
        tokenMarkupOverride[tokenId] = _markupBasisPoints;
        emit TokenMarkupOverrideSet(tokenId, _markupBasisPoints);
    }

    function getEffectiveMarkup(uint256 tokenId) public view returns (uint256) {
        if (!markupEnabled) return 0;
        uint256 override_ = tokenMarkupOverride[tokenId];
        return override_ > 0 ? override_ : markupBasisPoints;
    }

    function setMarkupEnabled(bool _enabled) external onlyRole(DEFAULT_ADMIN_ROLE) {
        markupEnabled = _enabled;
    }

    function calculatePriceWithMarkup(uint256 basePrice, uint256 tokenId) public view returns (uint256 finalPrice) {
        uint256 effectiveMarkup = getEffectiveMarkup(tokenId);
        if (effectiveMarkup == 0) return basePrice;

        unchecked {
            uint256 markupAmount = (basePrice * effectiveMarkup) / 10000;
            return basePrice + markupAmount;
        }
    }

    // ============ GOLD ORACLE FUNCTIONS ============
    function _getOraclePriceView(AggregatorV3Interface oracle) internal view returns (int256 price, bool success) {
        if (address(oracle) == address(0)) return (0, false);

        try oracle.latestRoundData() returns (
            uint80 roundId,
            int256 answer,
            uint256 /* startedAt */,
            uint256 updatedAt,
            uint80 /* answeredInRound */
        ) {
            if (roundId == 0) return (0, false);
            if (answer <= 0) return (0, false);
            if (updatedAt == 0) return (0, false);
            if (block.timestamp - updatedAt > oracleStaleThreshold) return (0, false);

            return (answer, true);
        } catch {
            return (0, false);
        }
    }

    function getGoldPrice() public view returns (uint256 price, bool fromOracle) {
        if (useManualPrice || address(goldPriceOracle) == address(0)) {
            return (manualGoldPrice, false);
        }

        (int256 primaryPrice, bool primarySuccess) = _getOraclePriceView(goldPriceOracle);
        (int256 secondaryPrice, bool secondarySuccess) = _getOraclePriceView(secondaryOracle);

        if (!primarySuccess && !secondarySuccess) {
            return (manualGoldPrice, false);
        }

        if (!primarySuccess) {
            if (lastOraclePrice != 0) {
                int256 deviation = ((secondaryPrice - lastOraclePrice) * 10000) / lastOraclePrice;
                if (SignedMath.abs(deviation) > MAX_ORACLE_DEVIATION_BPS) {
                    return (manualGoldPrice, false);
                }
            }
            return (uint256(secondaryPrice), true);
        }

        if (secondarySuccess) {
            int256 deviation = ((primaryPrice - secondaryPrice) * 10000) / secondaryPrice;
            if (SignedMath.abs(deviation) > MAX_ORACLE_DEVIATION_BPS) {
                return (manualGoldPrice, false);
            }
        }

        if (lastOraclePrice != 0) {
            int256 deviation = ((primaryPrice - lastOraclePrice) * 10000) / lastOraclePrice;
            if (SignedMath.abs(deviation) > MAX_ORACLE_DEVIATION_BPS) {
                return (manualGoldPrice, false);
            }
        }

        return (uint256(primaryPrice), true);
    }

    function updateOraclePrice() external returns (uint256 price, bool fromOracle) {
        (price, fromOracle) = getGoldPrice();

        if (fromOracle) {
            lastOraclePrice = int256(price);
            lastOracleUpdate = block.timestamp;
            emit GoldPriceUpdated(price, true, block.timestamp);
        }

        return (price, fromOracle);
    }

    function getGoldPricePerGram() public view returns (uint256 pricePerGram) {
        (uint256 pricePerOunce, ) = getGoldPrice();
        unchecked {
            return (pricePerOunce * 1e8) / GRAMS_PER_OUNCE;
        }
    }

    function calculateGoldValue(uint256 tokenId, uint256 amount) public view returns (uint256 value) {
        TokenConfig memory config = tokenConfigs[tokenId];
        if (!config.exists) revert TokenTypeNotExists(tokenId);

        uint256 pricePerGram = getGoldPricePerGram();
        unchecked {
            return (config.goldGrams * pricePerGram * amount) / 1e18;
        }
    }

    function setGoldOracle(address _oracle) external onlyRole(ORACLE_ADMIN_ROLE) {
        if (_oracle == address(0)) revert ZeroAddress();

        bytes32 parameter = keccak256("goldPriceOracle");
        _createTimelock(parameter, uint256(uint160(_oracle)));
    }

    function setSecondaryOracle(address _oracle) external onlyRole(ORACLE_ADMIN_ROLE) {
        if (_oracle == address(0)) revert ZeroAddress();

        bytes32 parameter = keccak256("secondaryOracle");
        _createTimelock(parameter, uint256(uint160(_oracle)));
    }

    function setManualGoldPrice(uint256 _price) external onlyRole(PRICE_SETTER_ROLE) {
        manualGoldPrice = _price;
        lastOracleUpdate = block.timestamp;
        emit GoldPriceUpdated(_price, false, block.timestamp);
    }

    function setUseManualPrice(bool _useManual) external onlyRole(ORACLE_ADMIN_ROLE) {
        useManualPrice = _useManual;
    }

    function setOracleStaleThreshold(uint256 _threshold) external onlyRole(ORACLE_ADMIN_ROLE) {
        oracleStaleThreshold = _threshold;
    }

    // ============ TOKEN MANAGEMENT ============
    function createTokenType(
        uint256 tokenId,
        string memory name,
        string memory description,
        uint256 goldGrams,
        uint256 maxSupply,
        uint256 mintPrice,
        bool transferrable,
        bool burnable,
        string memory tokenURI
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (tokenConfigs[tokenId].exists) revert TokenTypeAlreadyExists(tokenId);

        tokenConfigs[tokenId] = TokenConfig({
            goldGrams: goldGrams,
            maxSupply: maxSupply,
            mintPrice: mintPrice,
            transferrable: transferrable,
            burnable: burnable,
            exists: true,
            name: name,
            description: description
        });

        if (bytes(tokenURI).length > 0) {
            _setURI(tokenId, tokenURI);
            emit TokenURIUpdated(tokenId, tokenURI);
        }

        emit TokenTypeCreated(tokenId, name, goldGrams, maxSupply);
    }

    function updateTokenConfig(
        uint256 tokenId,
        uint256 mintPrice,
        bool transferrable,
        bool burnable
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (!tokenConfigs[tokenId].exists) revert TokenTypeNotExists(tokenId);

        tokenConfigs[tokenId].mintPrice = mintPrice;
        tokenConfigs[tokenId].transferrable = transferrable;
        tokenConfigs[tokenId].burnable = burnable;

        emit TokenConfigUpdated(tokenId, mintPrice, transferrable, burnable);
    }

    // ============ MINTING ============
    function mint(
        address to,
        uint256 tokenId,
        uint256 amount,
        bytes memory data
    ) external payable nonReentrant whenNotPaused checkPauseDuration {
        TokenConfig memory config = tokenConfigs[tokenId];
        if (!config.exists) revert TokenTypeNotExists(tokenId);

        if (config.maxSupply > 0) {
            uint256 currentSupply = totalSupply(tokenId);
            if (currentSupply + amount > config.maxSupply) {
                revert MaxSupplyExceeded(tokenId, amount, config.maxSupply - currentSupply);
            }
        }

        uint256 baseCost = _calculateMintCostBase(config, tokenId, amount);
        uint256 totalCost = calculatePriceWithMarkup(baseCost, tokenId);

        if (msg.value < totalCost) revert InsufficientPayment(totalCost, msg.value);

        _mint(to, tokenId, amount, data);
        emit TokenMinted(to, tokenId, amount, totalCost);

        if (msg.value > totalCost) {
            (bool success, ) = payable(msg.sender).call{value: msg.value - totalCost}("");
            if (!success) revert TransferFailed("Refund failed");
        }
    }

    function adminMint(
        address to,
        uint256 tokenId,
        uint256 amount,
        bytes memory data
    ) external onlyRole(MINTER_ROLE) whenNotPaused checkPauseDuration {
        TokenConfig memory config = tokenConfigs[tokenId];
        if (!config.exists) revert TokenTypeNotExists(tokenId);

        if (config.maxSupply > 0) {
            uint256 currentSupply = totalSupply(tokenId);
            if (currentSupply + amount > config.maxSupply) {
                revert MaxSupplyExceeded(tokenId, amount, config.maxSupply - currentSupply);
            }
        }

        _mint(to, tokenId, amount, data);
        emit TokenMinted(to, tokenId, amount, 0);
    }

    function batchMint(
        address to,
        uint256[] memory tokenIds,
        uint256[] memory amounts,
        bytes memory data
    ) external payable nonReentrant whenNotPaused checkPauseDuration {
        if (tokenIds.length != amounts.length) revert ArrayLengthMismatch();

        uint256 totalCost;
        uint256 baseCost;
        uint256 length = tokenIds.length;

        for (uint256 i = 0; i < length; ) {
            TokenConfig memory config = tokenConfigs[tokenIds[i]];
            if (!config.exists) revert TokenTypeNotExists(tokenIds[i]);

            if (config.maxSupply > 0) {
                uint256 currentSupply = totalSupply(tokenIds[i]);
                if (currentSupply + amounts[i] > config.maxSupply) {
                    revert MaxSupplyExceeded(tokenIds[i], amounts[i], config.maxSupply - currentSupply);
                }
            }

            uint256 itemBaseCost = _calculateMintCostBase(config, tokenIds[i], amounts[i]);
            uint256 itemTotalCost = calculatePriceWithMarkup(itemBaseCost, tokenIds[i]);

            unchecked {
                totalCost += itemTotalCost;
                baseCost += itemBaseCost;
                ++i;
            }
        }

        if (msg.value < totalCost) revert InsufficientPayment(totalCost, msg.value);

        _mintBatch(to, tokenIds, amounts, data);

        if (msg.value > totalCost) {
            (bool success, ) = payable(msg.sender).call{value: msg.value - totalCost}("");
            if (!success) revert TransferFailed("Refund failed");
        }
    }

    function _calculateMintCostBase(
        TokenConfig memory config,
        uint256 tokenId,
        uint256 amount
    ) internal view returns (uint256) {
        uint256 pricePerGram = getGoldPricePerGram();
        unchecked {
            uint256 goldValuePremium = (config.goldGrams * pricePerGram * amount) / 1e18;
            return (config.mintPrice * amount) + goldValuePremium;
        }
    }

    // ============ GOLD REDEMPTION ============
    function requestRedemption(uint256 tokenId, uint256 amount) external whenNotPaused checkPauseDuration {
        if (!tokenConfigs[tokenId].exists) revert TokenTypeNotExists(tokenId);
        if (!redemptionEnabled[tokenId]) revert RedemptionNotEnabled(tokenId);
        if (!tokenConfigs[tokenId].burnable) revert BurnNotAllowed(tokenId);
        if (hasRedeemed[tokenId][msg.sender]) revert AlreadyRedeemed(tokenId, msg.sender);

        uint256 balance = balanceOf(msg.sender, tokenId);
        if (balance < amount) revert InsufficientBalance(amount, balance);

        redemptionRequests[tokenId][msg.sender] = amount;
        emit RedemptionRequested(msg.sender, tokenId, amount);
    }

    function processRedemption(uint256 tokenId) external nonReentrant whenNotPaused checkPauseDuration {
        uint256 amount = redemptionRequests[tokenId][msg.sender];
        if (amount == 0) revert RedemptionNotRequested(tokenId, msg.sender);
        if (hasRedeemed[tokenId][msg.sender]) revert AlreadyRedeemed(tokenId, msg.sender);

        TokenConfig memory config = tokenConfigs[tokenId];
        if (!config.exists) revert TokenTypeNotExists(tokenId);
        if (!redemptionEnabled[tokenId]) revert RedemptionNotEnabled(tokenId);

        uint256 pricePerGram = getGoldPricePerGram();
        uint256 goldValue = (config.goldGrams * pricePerGram * amount) / 1e18;

        _burn(msg.sender, tokenId, amount);
        hasRedeemed[tokenId][msg.sender] = true;
        delete redemptionRequests[tokenId][msg.sender];

        emit GoldRedeemed(msg.sender, tokenId, amount, goldValue);
        emit RedemptionProcessed(msg.sender, tokenId, amount);
    }

    function setRedemptionEnabled(uint256 tokenId, bool enabled) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (!tokenConfigs[tokenId].exists) revert TokenTypeNotExists(tokenId);
        redemptionEnabled[tokenId] = enabled;
    }

    // ============ ROYALTIES ============
    function _setDefaultRoyalty(address receiver, uint96 feeNumerator) internal {
        if (feeNumerator > 10000) revert InvalidRoyalty();
        _defaultRoyalty = RoyaltyInfo(receiver, feeNumerator);
    }

    function setDefaultRoyalty(address receiver, uint96 feeNumerator) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setDefaultRoyalty(receiver, feeNumerator);
    }

    function setTokenRoyalty(uint256 tokenId, address receiver, uint96 feeNumerator) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (feeNumerator > 10000) revert InvalidRoyalty();
        _tokenRoyalties[tokenId] = RoyaltyInfo(receiver, feeNumerator);
    }

    function royaltyInfo(uint256 tokenId, uint256 salePrice) external view returns (address, uint256) {
        RoyaltyInfo memory royalty = _tokenRoyalties[tokenId];
        if (royalty.receiver == address(0)) royalty = _defaultRoyalty;

        unchecked {
            return (royalty.receiver, (salePrice * royalty.royaltyFraction) / 10000);
        }
    }

    // ============ TRANSFER RESTRICTIONS ============
    function _update(
        address from,
        address to,
        uint256[] memory ids,
        uint256[] memory values
    ) internal virtual override(ERC1155, ERC1155Supply) {
        if (from != address(0) && to != address(0)) {
            uint256 length = ids.length;
            for (uint256 i = 0; i < length; ) {
                if (!tokenConfigs[ids[i]].transferrable) revert TransferNotAllowed(ids[i]);
                unchecked { ++i; }
            }
        }
        super._update(from, to, ids, values);
    }

    // ============ BURN RESTRICTIONS ============
    function burn(address account, uint256 id, uint256 value) public virtual override {
        if (!tokenConfigs[id].burnable) revert BurnNotAllowed(id);
        super.burn(account, id, value);
    }

    function burnBatch(address account, uint256[] memory ids, uint256[] memory values) public virtual override {
        uint256 length = ids.length;
        for (uint256 i = 0; i < length; ) {
            if (!tokenConfigs[ids[i]].burnable) revert BurnNotAllowed(ids[i]);
            unchecked { ++i; }
        }
        super.burnBatch(account, ids, values);
    }

    // ============ URI MANAGEMENT ============
    function uri(uint256 tokenId) public view virtual override(ERC1155, ERC1155URIStorage) returns (string memory) {
        return super.uri(tokenId);
    }

    function setBaseURI(string memory newuri) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setBaseURI(newuri);
        emit BaseURIUpdated(newuri);
    }

    function setTokenURI(uint256 tokenId, string memory tokenURI) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setURI(tokenId, tokenURI);
        emit TokenURIUpdated(tokenId, tokenURI);
    }

    // ============ ADMIN FUNCTIONS ============
    function pause() external onlyRole(PAUSER_ROLE) {
        pausedAt = block.timestamp;
        unpauseTime = 0;
        _pause();
    }

    function pauseFor(uint256 duration) external onlyRole(PAUSER_ROLE) {
        if (duration > MAX_PAUSE_DURATION) revert PauseDurationExceeded();
        pausedAt = block.timestamp;
        unpauseTime = block.timestamp + duration;
        _pause();
    }

    function unpause() external onlyRole(PAUSER_ROLE) {
        if (unpauseTime != 0 && block.timestamp < unpauseTime) revert PauseDurationExceeded();
        pausedAt = 0;
        unpauseTime = 0;
        _unpause();
    }

    function withdraw() external onlyRole(DEFAULT_ADMIN_ROLE) nonReentrant {
        uint256 balance = address(this).balance;
        (bool success, ) = payable(msg.sender).call{value: balance}("");
        if (!success) revert TransferFailed("Withdraw failed");
    }

    function withdrawTo(address to) external onlyRole(TREASURY_ADMIN_ROLE) nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        uint256 balance = address(this).balance;
        (bool success, ) = payable(to).call{value: balance}("");
        if (!success) revert TransferFailed("Withdraw failed");
    }

    function rescueERC20(address token, address to, uint256 amount) external onlyRole(RESCUER_ROLE) nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).transfer(to, amount);
    }

    function setRedemptionTreasury(address _treasury) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_treasury == address(0)) revert ZeroAddress();

        bytes32 parameter = keccak256("redemptionTreasury");
        _createTimelock(parameter, uint256(uint160(_treasury)));
    }

    receive() external payable {
        revert DirectTransferNotAllowed();
    }

    // ============ VIEW FUNCTIONS ============
    function getTokenConfig(uint256 tokenId) external view returns (TokenConfig memory) {
        return tokenConfigs[tokenId];
    }

    function getMintCostBreakdown(
        uint256 tokenId,
        uint256 amount
    ) external view returns (
        uint256 baseMintPrice,
        uint256 goldValuePremium,
        uint256 markupAmount,
        uint256 totalCost
    ) {
        TokenConfig memory config = tokenConfigs[tokenId];
        if (!config.exists) revert TokenTypeNotExists(tokenId);

        baseMintPrice = config.mintPrice * amount;
        goldValuePremium = calculateGoldValue(tokenId, amount);
        uint256 baseCost = baseMintPrice + goldValuePremium;
        totalCost = calculatePriceWithMarkup(baseCost, tokenId);
        unchecked {
            markupAmount = totalCost - baseCost;
        }
    }

    function getFeeConfig() external view returns (
        uint256 _markupBasisPoints,
        bool _markupEnabled
    ) {
        return (
            markupBasisPoints,
            markupEnabled
        );
    }

    function supportsInterface(bytes4 interfaceId)
        public
        view
        virtual
        override(ERC1155, AccessControl)
        returns (bool)
    {
        return super.supportsInterface(interfaceId);
    }
}
