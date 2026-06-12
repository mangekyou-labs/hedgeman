import { useContractRead } from "wagmi";
import { HOOK_ADDRESS, HOOK_ABI, REBALANCER_ADDRESS, REBALANCER_ABI } from "../config/contracts";
import { truncateAddress } from "../utils/format";

export function ContractStatus() {
  const { data: paused } = useContractRead({
    address: HOOK_ADDRESS || undefined,
    abi: HOOK_ABI,
    functionName: "paused",
    query: { enabled: !!HOOK_ADDRESS },
  });

  const { data: owner } = useContractRead({
    address: HOOK_ADDRESS || undefined,
    abi: HOOK_ABI,
    functionName: "owner",
    query: { enabled: !!HOOK_ADDRESS },
  });

  const { data: pendingOwner } = useContractRead({
    address: HOOK_ADDRESS || undefined,
    abi: HOOK_ABI,
    functionName: "pendingOwner",
    query: { enabled: !!HOOK_ADDRESS },
  });

  const { data: usdcSentinel } = useContractRead({
    address: HOOK_ADDRESS || undefined,
    abi: HOOK_ABI,
    functionName: "usdcSentinel",
    query: { enabled: !!HOOK_ADDRESS },
  });

  const { data: maxNotional } = useContractRead({
    address: HOOK_ADDRESS || undefined,
    abi: HOOK_ABI,
    functionName: "maxNotional",
    query: { enabled: !!HOOK_ADDRESS },
  });

  const { data: poolManager } = useContractRead({
    address: HOOK_ADDRESS || undefined,
    abi: HOOK_ABI,
    functionName: "poolManager",
    query: { enabled: !!HOOK_ADDRESS },
  });

  const { data: hookAllowedOnRebalancer } = useContractRead({
    address: REBALANCER_ADDRESS || undefined,
    abi: REBALANCER_ABI,
    functionName: "allowedHooks",
    args: HOOK_ADDRESS ? [HOOK_ADDRESS as `0x${string}`] : undefined,
    query: { enabled: !!REBALANCER_ADDRESS && !!HOOK_ADDRESS },
  });

  const { data: rebalancerOwner } = useContractRead({
    address: REBALANCER_ADDRESS || undefined,
    abi: REBALANCER_ABI,
    functionName: "owner",
    query: { enabled: !!REBALANCER_ADDRESS },
  });

  const hookNotDeployed = !HOOK_ADDRESS;
  const rebalancerNotDeployed = !REBALANCER_ADDRESS;

  return (
    <div className="space-y-4">
      <h2 className="text-lg font-semibold">Contract Status</h2>

      <div className="card">
        <h3 className="text-sm font-semibold text-[--muted] uppercase tracking-wider mb-3">
          CrossPoolHedgeHook
        </h3>
        {hookNotDeployed ? (
          <p className="text-[--muted] text-sm">Contract not deployed yet. Set HOOK_ADDRESS in config/contracts.ts after deploy.</p>
        ) : (
          <div className="space-y-3">
            <StatusRow label="Hook Address" value={HOOK_ADDRESS} />
            <StatusRow label="PoolManager" value={poolManager ? truncateAddress(poolManager as `0x${string}`) : "—"} />
            <StatusRow
              label="Paused"
              value={paused !== undefined ? (paused ? "Yes ⚠️" : "No ✓") : "—"}
              valueClass={paused ? "text-[--error]" : "text-[--success]"}
            />
            <StatusRow label="Owner" value={owner ? truncateAddress(owner as `0x${string}`) : "—"} />
            <StatusRow
              label="Pending Owner"
              value={
                pendingOwner && pendingOwner !== "0x0000000000000000000000000000000000000000"
                  ? truncateAddress(pendingOwner as `0x${string}`)
                  : "None"
              }
            />
            <StatusRow
              label="USDC Sentinel"
              value={
                usdcSentinel && usdcSentinel !== "0x0000000000000000000000000000000000000000"
                  ? truncateAddress(usdcSentinel as `0x${string}`)
                  : "Not set (fallback mode)"
              }
            />
            <StatusRow label="Max Notional" value={maxNotional ? maxNotional.toString() : "—"} />
          </div>
        )}
      </div>

      <div className="card">
        <h3 className="text-sm font-semibold text-[--muted] uppercase tracking-wider mb-3">
          LiquidityRebalancer
        </h3>
        {rebalancerNotDeployed ? (
          <p className="text-[--muted] text-sm">Contract not deployed yet. Set REBALANCER_ADDRESS in config/contracts.ts after deploy.</p>
        ) : (
          <div className="space-y-3">
            <StatusRow label="Rebalancer Address" value={REBALANCER_ADDRESS} />
            <StatusRow label="Rebalancer Owner" value={rebalancerOwner ? truncateAddress(rebalancerOwner as `0x${string}`) : "—"} />
            <StatusRow
              label="Hook Allowed on Rebalancer"
              value={hookAllowedOnRebalancer !== undefined ? (hookAllowedOnRebalancer ? "Yes ✓" : "No ⚠️") : "—"}
              valueClass={hookAllowedOnRebalancer ? "text-[--success]" : hookAllowedOnRebalancer === false ? "text-[--error]" : ""}
            />
          </div>
        )}
      </div>

      <div className="card bg-[--accent-dim] border-[--accent]">
        <p className="text-sm">
          <strong>Note:</strong> The two-way allowlist (F-15) requires both{" "}
          <code className="mono text-xs">hook.rebalancers[addr]</code> AND{" "}
          <code className="mono text-xs">rebalancer.allowedHooks[hook]</code> to be true.
          Check the "Contract Status" tab after deploy to verify both gates are wired.
        </p>
      </div>
    </div>
  );
}

function StatusRow({
  label,
  value,
  valueClass = "",
}: {
  label: string;
  value: string;
  valueClass?: string;
}) {
  return (
    <div className="flex items-center justify-between text-sm">
      <span className="text-[--muted]">{label}</span>
      <span className={`mono ${valueClass}`}>{value}</span>
    </div>
  );
}