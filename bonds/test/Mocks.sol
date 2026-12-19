// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract MockToken is ERC20 {
    uint8 internal immutable _dec;

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _dec = d;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }
}

/// @dev Takes 1% of every transfer: bonds must refuse it.
contract TaxToken is MockToken {
    constructor() MockToken("Tax", "TAX", 18) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 tax = value / 100;
            super._update(from, address(0xdead), tax);
            value -= tax;
        }
        super._update(from, to, value);
    }
}

/// @dev Answers StateLibrary.getSlot0 (it reads one slot through extsload).
contract MockPoolManager {
    uint160 public sqrtP;

    function setSqrtP(uint160 s) external {
        sqrtP = s;
    }

    function extsload(bytes32) external view returns (bytes32) {
        return bytes32(uint256(sqrtP));
    }

    bool public unlocked;

    function setUnlocked(bool u) external {
        unlocked = u;
    }

    function exttload(bytes32) external view returns (bytes32) {
        return unlocked ? bytes32(uint256(1)) : bytes32(0);
    }
}

contract MockPosm {
    function setApprovalForAll(address, bool) external {}
}

contract MockSafe {
    uint256 public threshold;

    constructor(uint256 t) {
        threshold = t;
    }

    function getThreshold() external view returns (uint256) {
        return threshold;
    }

    function exec(address target, bytes calldata data) external returns (bytes memory) {
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        return ret;
    }
}

contract MockShadowBond {
    address public ASSET;
    uint256 public minDeposit;
    bool public paused;
    bool public broken;
    uint256 public issued;
    address public lastTo;

    constructor(address asset, uint256 min) {
        ASSET = asset;
        minDeposit = min;
    }

    uint256 public pullBps = 10_000;

    function setBroken(bool b) external {
        broken = b;
    }

    function setPullBps(uint256 b) external {
        pullBps = b;
    }

    function isTerm(uint64 t) external pure returns (bool) {
        return t == 90 days;
    }

    function issue(uint256 amount, uint64, address to) external returns (uint256) {
        require(!broken, "broken");
        amount = (amount * pullBps) / 10_000;
        IERC20(ASSET).transferFrom(msg.sender, address(this), amount);
        issued += amount;
        lastTo = to;
        return 1;
    }
}
