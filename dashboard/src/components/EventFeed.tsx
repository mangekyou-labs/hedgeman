import { usePublicClient } from "wagmi";
import { HOOK_ADDRESS, HOOK_ABI, PRICE_SOURCE_LABELS } from "../config/contracts";
import { useState, useEffect } from "react";
import type { RebalanceSignal, RebalanceRequiredV2Event, RebalanceRequiredEvent } from "../types";
import { truncateHash, formatUsdcWithSymbol, formatLiquidity, formatCurrencyLabel } from "../utils/format";

export function EventFeed() {
  const [signals, setSignals] = useState<RebalanceSignal[]>([]);
  const [executedHedgeIds, setExecutedHedgeIds] = useState<Set<string>>(new Set());
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [filter, setFilter] = useState<"all" | "v2" | "v1-deprecated">("v2");
  const publicClient = usePublicClient();

  useEffect(() => {
    if (!publicClient || !HOOK_ADDRESS) return;
    const client = publicClient;

    async function fetchEvents() {
      try {
        setLoading(true);
        const currentBlock = await client.getBlockNumber();
        const fromBlock = currentBlock > 10000n ? currentBlock - 10000n : 0n;

        const [v2Logs, v1Logs, hedgeLogs] = await Promise.all([
          client.getContractEvents({
            address: HOOK_ADDRESS as `0x${string}`,
            abi: HOOK_ABI,
            eventName: "RebalanceRequiredV2",
            fromBlock,
            toBlock: currentBlock,
          }),
          client.getContractEvents({
            address: HOOK_ADDRESS as `0x${string}`,
            abi: HOOK_ABI,
            eventName: "RebalanceRequired",
            fromBlock,
            toBlock: currentBlock,
          }),
          client.getContractEvents({
            address: HOOK_ADDRESS as `0x${string}`,
            abi: HOOK_ABI,
            eventName: "HedgeExecuted",
            fromBlock,
            toBlock: currentBlock,
          }),
        ]);

        const v2Signals: RebalanceRequiredV2Event[] = (v2Logs as any[]).map((log) => ({
          hedgeId: log.args.hedgeId as `0x${string}`,
          positionA: log.args.positionA as `0x${string}`,
          positionB: log.args.positionB as `0x${string}`,
          notionalImbalanceUSDC: (log.args.notionalImbalanceUSDC ?? 0n) as bigint,
          absNotionalImbalanceUSDC: (log.args.absNotionalImbalanceUSDC ?? 0n) as bigint,
          swapCurrency: log.args.swapCurrency as `0x${string}`,
          priceSourceTag: log.args.priceSourceTag as `0x${string}`,
          blockNumber: log.blockNumber as bigint,
          transactionHash: log.transactionHash as `0x${string}`,
          source: "v2" as const,
        }));

        const v1Signals: RebalanceRequiredEvent[] = (v1Logs as any[]).map((log) => ({
          hedgeId: log.args.hedgeId as `0x${string}`,
          positionA: log.args.positionA as `0x${string}`,
          positionB: log.args.positionB as `0x${string}`,
          liquidityImbalance: (log.args.liquidityImbalance ?? 0n) as bigint,
          absImbalance: (log.args.absImbalance ?? 0n) as bigint,
          swapCurrency: log.args.swapCurrency as `0x${string}`,
          blockNumber: log.blockNumber as bigint,
          transactionHash: log.transactionHash as `0x${string}`,
          source: "v1-deprecated" as const,
        }));

        // Deduplicate by hedgeId, prefer V2
        const deduplicated = new Map<string, RebalanceSignal>();
        for (const s of v2Signals) {
          deduplicated.set(s.hedgeId, s);
        }
        for (const s of v1Signals) {
          if (!deduplicated.has(s.hedgeId)) {
            deduplicated.set(s.hedgeId, s);
          }
        }

        const allSignals = [...deduplicated.values()].sort(
          (a, b) => Number(b.blockNumber) - Number(a.blockNumber)
        );

        setSignals(allSignals);
        setExecutedHedgeIds(new Set((hedgeLogs as any[]).map((l) => l.args.hedgeId as string).filter(Boolean)));
      } catch (err) {
        setError(err instanceof Error ? err.message : "Failed to fetch events");
      } finally {
        setLoading(false);
      }
    }

    fetchEvents();
    const interval = setInterval(fetchEvents, 15000);
    return () => clearInterval(interval);
  }, [publicClient]);

  const filtered = signals.filter((s) => {
    if (filter === "all") return true;
    return s.source === filter;
  });

  if (error) {
    return <div className="card"><p className="text-[--error]">{error}</p></div>;
  }

  return (
    <div className="space-y-4">
      <div className="flex items-center justify-between">
        <h2 className="text-lg font-semibold">Rebalance Signals</h2>
        <div className="flex gap-2">
          {(["v2", "all", "v1-deprecated"] as const).map((f) => (
            <button
              key={f}
              onClick={() => setFilter(f)}
              className={`px-3 py-1 text-xs rounded-full border transition-colors ${
                filter === f
                  ? "border-[--accent] text-[--accent] bg-[--accent-dim]"
                  : "border-[--card-border] text-[--muted] hover:text-[--foreground]"
              }`}
            >
              {f === "v2" ? "V2 (canonical)" : f === "all" ? "All" : "V1 (deprecated)"}
            </button>
          ))}
        </div>
      </div>

      {loading && signals.length === 0 ? (
        <div className="card"><p className="text-[--muted] animate-pulse">Loading signals...</p></div>
      ) : filtered.length === 0 ? (
        <div className="card">
          <p className="text-[--muted]">No rebalance signals found in the last 10,000 blocks.</p>
          <p className="text-sm text-[--muted] mt-2">
            Signals are emitted when a paired position is removed. The keeper should execute the rebalance.
          </p>
        </div>
      ) : (
        filtered.map((signal) => {
          const isExecuted = executedHedgeIds.has(signal.hedgeId);
          return (
            <div key={signal.hedgeId + signal.transactionHash} className="card">
              <div className="flex items-start justify-between mb-3">
                <div className="mono text-sm text-[--muted]">Block {signal.blockNumber.toString()}</div>
                <div className="flex gap-2">
                  <span className={`badge ${signal.source === "v2" ? "badge-accent" : "badge-muted"}`}>
                    {signal.source === "v2" ? "V2" : "V1 (deprecated)"}
                  </span>
                  <span className={`badge ${isExecuted ? "badge-success" : "badge-warning"}`}>
                    {isExecuted ? "Executed" : "Pending"}
                  </span>
                </div>
              </div>

              <div className="grid grid-cols-2 gap-4 text-sm mb-3">
                <div>
                  <div className="text-[--muted]">Hedge ID</div>
                  <div className="mono">{truncateHash(signal.hedgeId)}</div>
                </div>
                <div>
                  <div className="text-[--muted]">Swap Currency</div>
                  <div>{formatCurrencyLabel(signal.swapCurrency)}</div>
                </div>
                <div>
                  <div className="text-[--muted]">Position A</div>
                  <div className="mono">{truncateHash(signal.positionA)}</div>
                </div>
                <div>
                  <div className="text-[--muted]">Position B</div>
                  <div className="mono">{truncateHash(signal.positionB)}</div>
                </div>
              </div>

              {signal.source === "v2" ? (
                <div className="grid grid-cols-3 gap-4 text-sm pt-3 border-t border-[--card-border]">
                  <div>
                    <div className="text-[--muted]">Notional Imbalance (USDC)</div>
                    <div className="font-medium">
                      {formatUsdcWithSymbol((signal as RebalanceRequiredV2Event).absNotionalImbalanceUSDC)}
                    </div>
                  </div>
                  <div>
                    <div className="text-[--muted]">Net (signed)</div>
                    <div className="font-medium">
                      {formatUsdcWithSymbol((signal as RebalanceRequiredV2Event).notionalImbalanceUSDC)}
                    </div>
                  </div>
                  <div>
                    <div className="text-[--muted]">Price Source</div>
                    <div className="font-medium">
                      {PRICE_SOURCE_LABELS[(signal as RebalanceRequiredV2Event).priceSourceTag] ?? truncateHash((signal as RebalanceRequiredV2Event).priceSourceTag)}
                    </div>
                  </div>
                </div>
              ) : (
                <div className="grid grid-cols-2 gap-4 text-sm pt-3 border-t border-[--card-border]">
                  <div>
                    <div className="text-[--muted]">Liquidity Imbalance</div>
                    <div className="font-medium">{formatLiquidity((signal as RebalanceRequiredEvent).absImbalance)}</div>
                  </div>
                  <div>
                    <div className="text-[--muted]">Net (signed)</div>
                    <div className="font-medium">{formatLiquidity((signal as RebalanceRequiredEvent).liquidityImbalance)}</div>
                  </div>
                </div>
              )}

              <div className="mt-3 pt-2 border-t border-[--card-border]">
                <a
                  href={`https://uniscan.xyz/tx/${signal.transactionHash}`}
                  target="_blank"
                  rel="noopener noreferrer"
                  className="text-xs text-[--accent] hover:underline"
                >
                  View on Uniscan →
                </a>
              </div>
            </div>
          );
        })
      )}
    </div>
  );
}