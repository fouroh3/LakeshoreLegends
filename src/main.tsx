import React, { Suspense, lazy } from "react";
import ReactDOM from "react-dom/client";
import App from "./App";
import FinalExaminerRaid from "./pages/battle/FinalExaminerRaid";
import "./index.css";
import "./battleScrollFix.css";
import "./finalExaminerVictory.css";
import "./finalExaminerCritical.css";
import "./finalExaminerBossCards.css";
import "./finalExaminerMinionEffects.css";
import "./finalExaminerClassDanger.css";
import "./finalExaminerImpactEffects.css";
import "./finalExaminerTeacherScroll.css";
import "./finalExaminerTeacherRoute";
import "./finalExaminerLiveTicker";
import "./finalExaminerVictoryGate";
import "./finalExaminerIdentityScale.css";
import "./finalExaminerSealBreakFix.css";
import "./finalExaminerBoardLayout";
import "./statBarFix.css";

const WorldPage = lazy(() => import("./world/WorldPage"));

const finalExaminerPath = window.location.pathname
  .replace(/^\/+|\/+$/g, "")
  .toLowerCase();

const isFinalExaminerRoute =
  finalExaminerPath === "finalexaminer" ||
  finalExaminerPath === "finalexaminer/teacher";

const isWorldRoute = finalExaminerPath === "world";

ReactDOM.createRoot(document.getElementById("root")!).render(
  <React.StrictMode>
    {isWorldRoute ? (
      <Suspense fallback={null}>
        <WorldPage />
      </Suspense>
    ) : isFinalExaminerRoute ? (
      <FinalExaminerRaid />
    ) : (
      <App />
    )}
  </React.StrictMode>
);
