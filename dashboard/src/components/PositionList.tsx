import { useAccount, useContractRead, usePublicClient } from "wagmi";
import { HOOK_ADDRESS, HOOK_ABI } from "../config/contracts";
import { useState, useEffect } from "react";
import type { HedgePosition } from "../types";
import { truncateAddress, formatLiquidity, formatCurrencyLabel, formatPoolLabel } from "../utils/format";

export function PositionList() {
  const [positions, setPositions] = useState<HedgePosition[]>([]);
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

    const positionIds = rawPositionIds as `0x${string}`[];
    if (positionIds.length === 0) {
      setPositions([]);
      setLoading(false);
      return;
    }

    async function fetchPositions() {
      try {
        setLoading(true);
        const results = await Promise.all(
          positionIds.map((id) =>
            client.readContract({
              address: HOOK_ADDRESS as `0x${string}`,
              abi: HOOK_ABI,
              functionName: "getPosition",
              args: [id],
            })
          )
        );
        const parsed = (results as any[]).map((r) => ({
          poolKey: {
            currency0: r[0]?.currency0 ?? r[0]?.[0] ?? "0x0",
            currency1: r[0]?.currency1 ?? r[0]?.[1] ?? "0x0",
            fee: Number(r[0]?.fee ?? r[0]?.[2] ?? 0),
            tickSpacing: Number(r[0]?.tickSpacing ?? r[0]?.[3] ?? 0),
            hooks: r[0]?.hooks ?? r[0]?.[4] ?? "0x0",
          },
          owner: r[1] as `0x${string}`,
          tickLower: Number(r[2]),
          tickUpper: Number(r[3]),
          salt: r[4] as `0x${string}`,
          liquidity: BigInt(r[5] ?? 0),
          hedgeId: r[6] as `0x${string}`,
          isActive: r[7] as boolean,
          sqrtPriceX96Cached: BigInt(r[8] ?? 0),
        }));
        setPositions(parsed);
      } catch (err) {
        setError(err instanceof Error ? err.message : "Failed to fetch positions");
      } finally {
        setLoading(false);
      }
    }

    fetchPositions();
  }, [rawPositionIds, publicClient]);

  if (!isConnected) {
    return <div className="card"><p className="text-[--muted]">Connect your wallet to view positions.</p></div>;
  }

  if (loading && positions.length === 0) {
    return <div className="card"><p className="text-[--muted] animate-pulse">Loading positions...</p></div>;
  }

  if (error) {
    return <div className="card"><p className="text-[--error]">{error}</p></div>;
  }

  if (positions.length === 0) {
    return (
      <div className="card">
        <p className="text-[--muted]">No positions found for {truncateAddress(address!)}.</p>
        <p className="text-sm text-[--muted] mt-2">
          Add liquidity to a pool with this hook attached to register a position.
        </p>
      </div>
    );
  }

  return (
    <div className="space-y-4">
      <h2 className="text-lg font-semibold">Your Positions ({positions.length})</h2>
      {positions.map((pos, i) => (
        <div key={i} className="card">
          <div className="flex items-start justify-between mb-3">
            <div>
              <div className="text-sm text-[--muted] mb-1">{formatPoolLabel(pos.poolKey)}</div>
              <div className="mono text-sm">Ticks: [{pos.tickLower}, {pos.tickUpper}]</div>
            </div>
            <span className={`badge ${pos.isActive ? "badge-success" : "badge-error"}`}>
              {pos.isActive ? "Active" : "Closed"}
            </span>
          </div>

          <div className="grid grid-cols-2 gap-4 text-sm">
            <div>
              <div className="text-[--muted]">Liquidity</div>
              <div className="font-medium">{formatLiquidity(pos.liquidity)}</div>
            </div>
            <div>
              <div className="text-[--muted]">Hedge ID</div>
              <div className="mono text-sm">
                {pos.hedgeId === "0x0000000000000000000000000000000000000000000000000000000000000000"
                  ? "— Unpaired"
                  : pos.hedgeId.slice(0, 10) + "..."}
              </div>
            </div>
            <div>
              <div className="text-[--muted]">Currency 0</div>
              <div>{formatCurrencyLabel(pos.poolKey.currency0)}</div>
            </div>
            <div>
              <div className="text-[--muted]">Currency 1</div>
              <div>{formatCurrencyLabel(pos.poolKey.currency1)}</div>
            </div>
          </div>

          {pos.hedgeId !== "0x0000000000000000000000000000000000000000000000000000000000000000" && (
            <div className="mt-3 pt-3 border-t border-[--card-border]">
              <span className="text-sm text-[--accent]">View hedge pair →</span>
            </div>
          )}
        </div>
      ))}
    </div>
  );
}