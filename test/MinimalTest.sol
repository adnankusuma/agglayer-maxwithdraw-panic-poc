// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @notice Minimal cheatcode interface + assertions so this PoC runs with a bare
/// Foundry install (no forge-std dependency).
interface Vm {
    function prank(address msgSender) external;
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function expectRevert(bytes calldata revertData) external;
    function expectRevert() external;
}

abstract contract MinimalTest {
    Vm internal constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    function makeAddr(string memory label) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(label)))));
    }

    function assertEq(uint256 a, uint256 b, string memory what) internal pure {
        if (a != b) {
            revert(
                string(
                    abi.encodePacked(
                        "assertEq failed: ", what, " left=", _toString(a), " right=", _toString(b)
                    )
                )
            );
        }
    }

    function assertEq(uint256 a, uint256 b) internal pure {
        assertEq(a, b, "");
    }

    function assertTrue(bool cond, string memory what) internal pure {
        if (!cond) revert(string(abi.encodePacked("assertTrue failed: ", what)));
    }

    function assertFalse(bool cond, string memory what) internal pure {
        if (cond) revert(string(abi.encodePacked("assertFalse failed: ", what)));
    }

    /// @notice Expect the next call to revert with Solidity Panic(0x12) (division by zero).
    function expectPanicDivZero() internal {
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", uint256(0x12)));
    }

    /// @notice Expect the next call to revert with Solidity Panic(0x11) (arithmetic underflow/overflow).
    function expectPanicUnderflow() internal {
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", uint256(0x11)));
    }

    function _toString(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint256 digits;
        uint256 t = v;
        while (t != 0) {
            digits++;
            t /= 10;
        }
        bytes memory buf = new bytes(digits);
        while (v != 0) {
            digits--;
            buf[digits] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        return string(buf);
    }
}
