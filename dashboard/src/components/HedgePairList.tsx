import { useAccount, useContractRead, usePublicClient } from "wagmi";
import { HOOK_ADDRESS, HOOK_ABI } from "../config/contracts";
import { useState, useEffect } from "react";
import type { HedgePair } from "../types";
import { truncateHash } from "../utils/format";

const ZERO_BYTES32 = "0x0000000000000000000000000000000000000000000000000000000000000000" as const;

export function HedgePairList() {
  const [pairs, setPairs] = useState<(HedgePair & { hedgeId: `0x${string}` })[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const { address, isConnected } = useAccount();
  const publicClient = usePublicClient();

  const { data: rawPositionIds } = useContractRead({
    address: HOOK_ADDRESS || undefined,
    abi: HOOK_ABI,
    functionName: "getOwnerPositions",
    args: address ? [address] : undefined,
    query: { enabled: !!address && !!HOOK_ADDRESS },
  });

  useEffect(() => {
    if (!rawPositionIds || !publicClient || !HOOK_ADDRESS) return;
    const client = publicClient;

    async function fetchPairs() {
      try {
        setLoading(true);
        const positionIds = rawPositionIds as unknown as `0x${string}`[];
        
        const positionData = await Promise.all(
          positionIds.map((id) =>
            client.readContract({
              address: HOOK_ADDRESS as `0x${string}`,
              abi: HOOK_ABI,
              functionName: "getPosition",
              args: [id],
            })
          )
        );

        const activeHedgeIds = new Set<`0x${string}`>();
        for (const pos of positionData as any[]) {
          const hedgeId = pos[6] as `0x${string}`;
          if (hedgeId !== ZERO_BYTES32) {
            activeHedgeIds.add(hedgeId);
          }
        }

        if (activeHedgeIds.size === 0) {
          setPairs([]);
          setLoading(false);
          return;
        }

        const pairResults = await Promise.all(
          [...activeHedgeIds].map((id) =>
            client.readContract({
              address: HOOK_ADDRESS as `0x${string}`,
              abi: HOOK_ABI,
              functionName: "getHedge",
              args: [id],
            })
          )
        );

        const hedgeIdArray = [...activeHedgeIds];
        setPairs(
          pairResults.map((r, i) => ({
            hedgeId: hedgeIdArray[i]!,
            positionA: (r as any)[0] as `0x${string}`,
            positionB: (r as any)[1] as `0x${string}`,
            targetNetDelta: (r as any)[2] as bigint,
            correlationScore: (r as any)[3] as bigint,
            executed: (r as any)[4] as boolean,
          }))
        );
      } catch (err) {
        setError(err instanceof Error ? err.message : "Failed to fetch hedge pairs");
      } finally {
        setLoading(false);
      }
    }

    fetchPairs();
  }, [rawPositionIds, publicClient]);

  if (!isConnected) {
    return <div className="card"><p className="text-[--muted]">Connect your wallet to view hedge pairs.</p></div>;
  }

  if (loading && pairs.length === 0) {
    return <div className="card"><p className="text-[--muted] animate-pulse">Loading hedge pairs...</p></div>;
  }

  if (error) {
    return <div className="card"><p className="text-[--error]">{error}</p></div>;
  }

  if (pairs.length === 0) {
    return (
      <div className="card">
        <p className="text-[--muted]">No hedge pairs found.</p>
        <p className="text-sm text-[--muted] mt-2">
          Positions become paired when a correlated match is found in another pool.
        </p>
      </div>
    );
  }

  return (
    <div className="space-y-4">
      <h2 className="text-lg font-semibold">Hedge Pairs ({pairs.length})</h2>
      {pairs.map((pair) => (
        <div key={pair.hedgeId} className="card">
          <div className="flex items-start justify-between mb-3">
            <div className="mono text-sm text-[--muted]">{truncateHash(pair.hedgeId)}</div>
            <span className={`badge ${pair.executed ? "badge-success" : "badge-warning"}`}>
              {pair.executed ? "Executed" : "Pending"}
            </span>
          </div>

          <div className="grid grid-cols-2 gap-4 text-sm mb-3">
            <div>
              <div className="text-[--muted]">Position A</div>
              <div className="mono">{truncateHash(pair.positionA)}</div>
            </div>
            <div>
              <div className="text-[--muted]">Position B</div>
              <div className="mono">{truncateHash(pair.positionB)}</div>
            </div>
            <div>
              <div className="text-[--muted]">Correlation Score</div>
              <div>{pair.correlationScore.toString()}</div>
            </div>
            <div>
              <div className="text-[--muted]">Net Delta</div>
              <div>{pair.targetNetDelta.toString()}</div>
            </div>
          </div>

          {pair.executed && (
            <div className="pt-2 border-t border-[--card-border]">
              <p className="text-sm text-[--success]">
                Rebalance signal was emitted. A keeper should execute the swap.
              </p>
            </div>
          )}
        </div>
      ))}
    </div>
  );
}