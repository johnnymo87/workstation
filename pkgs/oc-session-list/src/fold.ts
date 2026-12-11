import { statSync } from "node:fs";
import type { SessionWithStateRow } from "./goose.js";

/**
 * The row model for the session switcher.
 *
 * Pure, apart from an injectable directory stat. Everything here is a function
 * of rows the caller already has -- no DB, no clock. The Lua side
 * (session_switcher/model.lua) deliberately does NOT recompute any of it; it
 * annotates attachment and filters, nothing else.
 */

export type EffectiveState =
  | "error"
  | "blocked"
  | "retry"
  | "working"
  | "nodata"
  | "unknown"
  | "idle";

const SEVERITY: Record<EffectiveState, number> = {
  error: 0,
  blocked: 1,
  retry: 2,
  working: 3,
  nodata: 4,
  unknown: 5,
  idle: 6,
};

export const IDLE_RANK = SEVERITY.idle;

export function severityOf(state: EffectiveState | null | undefined): number {
  if (state == null) return Number.POSITIVE_INFINITY;
  const rank = SEVERITY[state];
  return rank === undefined ? Number.POSITIVE_INFINITY : rank;
}

export function effectiveStateOf(row: SessionWithStateRow): EffectiveState {
  if (row.unknown) return "unknown";
  if (row.error) return "error";
  if ((row.pendingPermissions?.length ?? 0) > 0 || (row.pendingQuestions?.length ?? 0) > 0) {
    return "blocked";
  }
  if (row.activity === "retry") return "retry";
  if (row.activity === "working") return "working";
  if (row.activity === "nodata") return "nodata";
  return "idle";
}

export interface FoldedRow extends SessionWithStateRow {
  effective_state: EffectiveState;
  /**
   * The session's directory no longer exists. Kept as its own field rather than
   * folded into `effective_state` because it is a different question: the state
   * is still true, it simply can never make progress.
   */
  dir_missing: boolean;
  /** Worst-of over ALL descendants' effective_state; null when childless. */
  child_state: EffectiveState | null;
  child_count: number;
  /** Attention tier actually used for ordering; 0 is most urgent. */
  sort_rank: number;
  /**
   * Render-only boolean indicating whether the row belongs to the pinned
   * attention group (sort_rank <= SEVERITY.blocked).
   */
  attention: boolean;
}

export interface FoldOptions {
  /** Injection seam for tests. Default: real fs. */
  statDir?: (dir: string) => boolean;
}

export function foldRows(rows: SessionWithStateRow[], options: FoldOptions = {}): FoldedRow[] {
  const dirCache = new Map<string, boolean>();
  const statDir =
    options.statDir ??
    ((dir: string) => {
      try {
        return statSync(dir).isDirectory();
      } catch {
        return false;
      }
    });
  const dirExists = (dir: string): boolean => {
    if (!dir) return true; // no directory recorded: nothing to disprove
    let hit = dirCache.get(dir);
    if (hit === undefined) {
      hit = statDir(dir);
      dirCache.set(dir, hit);
    }
    return hit;
  };

  interface Annotated {
    row: SessionWithStateRow;
    state: EffectiveState;
    dirMissing: boolean;
    rank: number;
  }

  const annotated: Annotated[] = rows.map((row) => {
    const state = effectiveStateOf(row);
    const dirMissing = !dirExists(row.directory);
    return {
      row,
      state,
      dirMissing,
      rank: dirMissing ? Math.max(severityOf(state), IDLE_RANK) : severityOf(state),
    };
  });

  interface Agg {
    childState: EffectiveState | null;
    childSeverity: number;
    childRank: number;
    childCount: number;
    maxActivity: number;
  }
  const aggByRoot = new Map<string, Agg>();

  for (const a of annotated) {
    const rootId = a.row.root_id;
    let agg = aggByRoot.get(rootId);
    if (!agg) {
      agg = {
        childState: null,
        childSeverity: Number.POSITIVE_INFINITY,
        childRank: Number.POSITIVE_INFINITY,
        childCount: 0,
        maxActivity: Number.NEGATIVE_INFINITY,
      };
      aggByRoot.set(rootId, agg);
    }
    const activity = a.row.lastActivity ?? a.row.time_updated;
    if (activity > agg.maxActivity) agg.maxActivity = activity;

    if (a.row.id !== rootId) {
      agg.childCount++;
      const sev = severityOf(a.state);
      if (sev < agg.childSeverity) {
        agg.childSeverity = sev;
        agg.childState = a.state;
      }
      if (a.rank < agg.childRank) agg.childRank = a.rank;
    }
  }

  const folded: FoldedRow[] = [];
  for (const a of annotated) {
    if (a.row.id !== a.row.root_id) continue;
    const agg = aggByRoot.get(a.row.root_id);
    const childRank = agg?.childRank ?? Number.POSITIVE_INFINITY;
    const rank = Math.min(a.rank, childRank);
    const sortRank = Number.isFinite(rank) ? rank : IDLE_RANK;
    const attention = sortRank <= SEVERITY.blocked;

    folded.push({
      ...a.row,
      effective_state: a.state,
      dir_missing: a.dirMissing,
      child_state: agg?.childState ?? null,
      child_count: agg?.childCount ?? 0,
      sort_rank: sortRank,
      attention,
      lastActivity: agg && Number.isFinite(agg.maxActivity) ? agg.maxActivity : a.row.lastActivity,
    });
  }

  folded.sort((x, y) => {
    if (x.attention !== y.attention) return x.attention ? -1 : 1;
    if (y.lastActivity !== x.lastActivity) return y.lastActivity - x.lastActivity;
    return x.id < y.id ? -1 : x.id > y.id ? 1 : 0;
  });

  return folded;
}
