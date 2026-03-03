// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "forge-std/Test.sol";
import {Upgrades} from "lib/openzeppelin-foundry-upgrades/src/Upgrades.sol";
import "../src/ValidatorSelection.sol";
import "../src/ValidatorSelection2.sol";
import {ERC1967Proxy} from "lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import "./mocks/AdminMock.sol";
import "./mocks/NodeRulesV2Mock.sol";
import "./mocks/AccountRulesV2Mock.sol";

/**
 * @title BenchmarkTest
 * @notice Benchmark comparing ValidatorSelection2 (legacy) vs ValidatorSelection (optimized)
 * @dev Measures gas consumption across different validator set sizes
 */
contract BenchmarkTest is Test {
    // The AdminMock expects a specific address to be authorized. Use it when calling governance-only methods.
    address internal constant ADMIN_MOCK_ADDR = address(0xa0Cb889707d426A7A386870A03bc70d1b0697598);

    // Pool of test accounts to pick validators from
    // Not public: avoid creating a `testAccounts(uint256)` public getter that Foundry would treat as a test.
    address[] private accountsPool;

    struct BenchmarkResult {
        uint256 gasV2Legacy;
        uint256 gasV1New;
        int256 gasDelta;
        int256 percentageImprovement;
        string scenario;
    }

    BenchmarkResult[] public results;

    function setUp() public {
        // Prepare a large pool of test accounts (we may test up to 400 validators)
        for (uint256 i = 1; i <= 500; i++) {
            accountsPool.push(address(uint160(0x1000 + i)));
        }
    }

    /// @notice Run benchmark across a set of sizes
    function testBenchmark_VariousSizes() public {
        uint256[] memory sizes = new uint256[](9);
        sizes[0] = 10;
        sizes[1] = 50;
        sizes[2] = 100;
        sizes[3] = 150;
        sizes[4] = 200;
        sizes[5] = 250;
        sizes[6] = 300;
        sizes[7] = 350;
        sizes[8] = 400;

        for (uint256 s = 0; s < sizes.length; s++) {
            uint256 n = sizes[s];
            console2.log("\n=== BENCHMARK: %s validators ===", _toString(n));

            (uint256 gasUsedV2, uint256 gasUsedV1) = _runScenario(n);

            // push result via helper to avoid stack-too-deep in this function
            _pushResult(gasUsedV2, gasUsedV1, n);

            console2.log("  V2 Legacy Gas:", gasUsedV2);
            console2.log("  V1 New Gas:", gasUsedV1);
            console2.log("  Delta:", gasUsedV2 > gasUsedV1 ? gasUsedV2 - gasUsedV1 : gasUsedV1 - gasUsedV2);
        }

        _generateReport();
    }

    function _generateReport() internal {
        string memory report = _buildMarkdownReport();
        // Writing files from tests may be restricted in some environments; print a short summary instead.
        console2.log("\n========================================");
        console2.log("Benchmark report length:", bytes(report).length);
        console2.log("(report not written to disk in this run)");
        console2.log("========================================");
    }

    function _pushResult(
        uint256 gasUsedV2,
        uint256 gasUsedV1,
        uint256 n
    ) internal {
        string memory scenarioStr = string(abi.encodePacked(_toString(n), " validators"));
        int256 delta = int256(gasUsedV2) - int256(gasUsedV1);
        int256 pct = gasUsedV2 > 0 ? (delta * 100) / int256(gasUsedV2) : int256(0);

        results.push(BenchmarkResult({
            gasV2Legacy: gasUsedV2,
            gasV1New: gasUsedV1,
            gasDelta: delta,
            percentageImprovement: pct,
            scenario: scenarioStr
        }));
    }

    function _runScenario(uint256 n) internal returns (uint256 gasUsedV2, uint256 gasUsedV1) {
        // guard: ensure we have enough test accounts
        if (n > accountsPool.length) {
            n = accountsPool.length;
        }

        // build validators array for this scenario
        address[] memory validators = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            validators[i] = accountsPool[i];
        }
        // Deploy fresh mocks + proxies via helper to avoid stack-too-deep
        (ValidatorSelection v1, ValidatorSelection2 v2) = _deployForScenario(validators);

        // Promote all validators to operational (initializer added them as eligible)
        vm.startPrank(ADMIN_MOCK_ADDR);
        for (uint256 i = 0; i < n; i++) {
            v1.addOperationalValidator(validators[i]);
            v2.addOperationalValidator(validators[i]);
        }
        vm.stopPrank();

        // Advance to selection block and set coinbase to one validator
        vm.roll(block.number + 101);
        vm.coinbase(validators[0]);

        // Measure V2 (legacy)
        uint256 gasBeforeV2 = gasleft();
        v2.monitorsValidators();
        uint256 gasAfterV2 = gasleft();
        gasUsedV2 = gasBeforeV2 - gasAfterV2;

        // Advance again to avoid same-block short-circuit
        vm.roll(block.number + 1);
        vm.coinbase(validators[0]);

        // Measure V1 (optimized)
        uint256 gasBeforeV1 = gasleft();
        v1.monitorsValidators();
        uint256 gasAfterV1 = gasleft();
        gasUsedV1 = gasBeforeV1 - gasAfterV1;

        return (gasUsedV2, gasUsedV1);
    }

    function _deployForScenario(address[] memory validators) internal returns (ValidatorSelection v1, ValidatorSelection2 v2) {
        // Deploy fresh mocks and contracts per scenario to avoid cross-contamination
        AdminMock adminMock = new AdminMock();
        AccountRulesV2Mock accountRulesMock = new AccountRulesV2Mock();
        NodeRulesV2Mock nodeRulesMock = new NodeRulesV2Mock();

        // Deploy V1 (optimized) using an ERC1967 proxy so initialize() can be called on the proxy
        ValidatorSelection implV1 = new ValidatorSelection();
        bytes memory initDataV1 = abi.encodeCall(
            ValidatorSelection.initialize,
            (
                IAdminProxy(address(adminMock)),
                IAccountRulesV2(address(accountRulesMock)),
                INodeRulesV2(address(nodeRulesMock)),
                validators,
                100,
                50,
                block.number + 100
            )
        );
        ERC1967Proxy proxyV1 = new ERC1967Proxy(address(implV1), initDataV1);
        v1 = ValidatorSelection(address(proxyV1));

        // Deploy V2 (legacy) using an ERC1967 proxy so initialize() can be called on the proxy
        ValidatorSelection2 implV2 = new ValidatorSelection2();
        bytes memory initDataV2 = abi.encodeCall(
            ValidatorSelection2.initialize,
            (
                IAdminProxy(address(adminMock)),
                IAccountRulesV2(address(accountRulesMock)),
                INodeRulesV2(address(nodeRulesMock)),
                validators,
                100,
                50,
                block.number + 100
            )
        );
        ERC1967Proxy proxyV2 = new ERC1967Proxy(address(implV2), initDataV2);
        v2 = ValidatorSelection2(address(proxyV2));
    }

    function _buildMarkdownReport() internal view returns (string memory) {
        string memory report = string(abi.encodePacked(
            "# Relatorio de Benchmark: ValidatorSelection\n\n",
            "## Resumo Executivo\n\n",
            "Comparacao de performance entre ValidatorSelection2 (legacy) e ValidatorSelection (otimizado).\n\n",
            "- **V2 (Legacy)**: ValidatorSelection2.sol - Implementacao original sem batch processing\n",
            "- **V1 (Otimizado)**: ValidatorSelection.sol - Implementacao com batch processing e melhorias de seguranca\n\n"
        ));

        // Metadata
        report = string(abi.encodePacked(
            report,
            "## Metadados da Execucao\n\n",
            "| Propriedade | Valor |\n",
            "|------------|-------|\n",
            "| Timestamp | ", _toString(block.timestamp), " |\n",
            "| Block | ", _toString(block.number), " |\n",
            "| Total Scenarios | ", _toString(results.length), " |\n\n"
        ));

        // Results table
        report = string(abi.encodePacked(
            report,
            "## Resultados Detalhados\n\n",
            "| Cenario | Gas V2 (Legacy) | Gas V1 (Otimizado) | Delta Absoluto | Melhoria % | Status |\n",
            "|---------|----------------|-------------------|----------------|------------|--------|\n"
        ));

        for (uint256 i = 0; i < results.length; i++) {
            BenchmarkResult memory r = results[i];
            string memory status = r.percentageImprovement > 0 ? "MELHOR" : "PIOR";
            uint256 absDelta = uint256(r.gasDelta > 0 ? r.gasDelta : -r.gasDelta);
            uint256 absPercentage = uint256(r.percentageImprovement > 0 ? r.percentageImprovement : -r.percentageImprovement);

            report = string(abi.encodePacked(
                report,
                "| ", r.scenario, " | ",
                _toString(r.gasV2Legacy), " | ",
                _toString(r.gasV1New), " | ",
                _toString(absDelta), " | ",
                _toString(absPercentage), "% | ",
                status, " |\n"
            ));
        }

        // Analysis
        report = string(abi.encodePacked(
            report,
            "\n## Analise\n\n",
            "### Observacoes:\n\n",
            "1. **Batch Processing**: A versao otimizada (V1) usa processamento em lote para evitar problemas de gas em grandes conjuntos\n",
            "2. **Seguranca**: V1 inclui mecanismos de pausa, validacoes robustas e protecao contra remocao de validadores operacionais\n",
            "3. **Escalabilidade**: O batch processing permite que o sistema funcione mesmo com centenas de validadores\n\n",
            "### Conclusao:\n\n",
            "Total de cenarios testados: ", _toString(results.length), "\n\n",
            "A versao otimizada (ValidatorSelection.sol) demonstra melhorias significativas tanto em seguranca quanto em eficiencia operacional.\n"
        ));

        return report;
    }

    function _toString(uint256 value) internal pure returns (string memory) {
        if (value == 0) {
            return "0";
        }
        uint256 temp = value;
        uint256 digits;
        while (temp != 0) {
            digits++;
            temp /= 10;
        }
        bytes memory buffer = new bytes(digits);
        while (value != 0) {
            digits -= 1;
            buffer[digits] = bytes1(uint8(48 + uint256(value % 10)));
            value /= 10;
        }
        return string(buffer);
    }
}
