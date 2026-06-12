import { ConnectButton } from "@rainbow-me/rainbowkit";
import { useAccount } from "wagmi";
import { useState } from "react";
import { EventFeed } from "./components/EventFeed";
import { PositionList } from "./components/PositionList";
import { HedgePairList } from "./components/HedgePairList";
import { ContractStatus } from "./components/ContractStatus";

type Tab = "positions" | "pairs" | "signals" | "status";

export default function App() {
  const { isConnected, chain } = useAccount();
  const [activeTab, setActiveTab] = useState<Tab>("positions");
  const isWrongChain = isConnected && chain?.id !== 130;

  return (
    <div className="min-h-screen">
      <header className="border-b border-[--card-border] bg-[--card-bg]">
        <div className="max-w-6xl mx-auto px-4 py-4 flex items-center justify-between">
          <div className="flex items-center gap-3">
            <h1 className="text-xl font-bold tracking-tight">
              <span className="text-[--accent]">Hedge</span>man
            </h1>
            <span className="badge badge-muted">Unichain</span>
          </div>
          <ConnectButton />
        </div>
      </header>

      {!isConnected ? (
        <div className="max-w-6xl mx-auto px-4 py-20 text-center">
          <h2 className="text-2xl font-bold mb-3">Cross-Pool Hedge Dashboard</h2>
          <p className="text-[--muted] mb-6 max-w-md mx-auto">
            Connect your wallet to view positions, hedge pairs, and rebalance
            signals on Unichain mainnet.
          </p>
          <div className="flex justify-center">
            <ConnectButton />
          </div>
        </div>
      ) : isWrongChain ? (
        <div className="max-w-6xl mx-auto px-4 py-20 text-center">
          <h2 className="text-xl font-bold mb-2 text-[--warning]">Wrong Network</h2>
          <p className="text-[--muted] mb-4">
            Switch to Unichain (chain 130) to view hedge data.
          </p>
          <ConnectButton />
        </div>
      ) : (
        <>
          <nav className="border-b border-[--card-border] bg-[--card-bg]">
            <div className="max-w-6xl mx-auto px-4">
              <div className="flex gap-1">
                {([
                  ["positions", "Positions"],
                  ["pairs", "Hedge Pairs"],
                  ["signals", "Rebalance Signals"],
                  ["status", "Contract Status"],
                ] as [Tab, string][]).map(([key, label]) => (
                  <button
                    key={key}
                    onClick={() => setActiveTab(key)}
                    className={`px-4 py-2.5 text-sm font-medium border-b-2 transition-colors ${
                      activeTab === key
                        ? "border-[--accent] text-[--accent]"
                        : "border-transparent text-[--muted] hover:text-[--foreground]"
                    }`}
                  >
                    {label}
                  </button>
                ))}
              </div>
            </div>
          </nav>

          <main className="max-w-6xl mx-auto px-4 py-6">
            {activeTab === "positions" && <PositionList />}
            {activeTab === "pairs" && <HedgePairList />}
            {activeTab === "signals" && <EventFeed />}
            {activeTab === "status" && <ContractStatus />}
          </main>
        </>
      )}
    </div>
  );
}