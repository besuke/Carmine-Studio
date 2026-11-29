import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, inject, it } from "vitest";
import { fetchPrdcSurrogate, fetchPrdcSurrogateSummary } from "../src/api/prdcSurrogate";

// Chapter 12.5: a network that learned the three-factor PRDC value, against rmql's automatic differentiation. The saved results
// are the offline script's (server/scripts/cnn/train_prdc_surrogate.R). The checks are of structure and consistency, and of the
// qualitative claim of the chapter (inside the range the value is close; outside it is not), not of an exact error.

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const saved = JSON.parse(readFileSync(path.join(root, "..", "server", "data", "cnn", "prdc_surrogate_results.json"), "utf8")) as {
  settings: { range_low: number[]; range_high: number[] };
  errors: { set: string; value_rmse: number }[];
  gradient_check: Record<string, number>;
};
const baseUrl = inject("apiBaseUrl");

describe("network that learned the three-factor PRDC (chapter 12.5)", () => {
  it("summarizes the saved results: the gradient check, the learning curve, six sets of errors", async () => {
    const d = await fetchPrdcSurrogateSummary({ baseUrl });
    expect(Math.max(...Object.values(d.gradient_check))).toBeLessThan(1e-6);
    expect(d.settings.range_low).toEqual(saved.settings.range_low);
    expect(d.errors.map((e) => e.set)).toEqual(saved.errors.map((e) => e.set));
    expect(d.learning_curve.at(-1)!.validation_mse).toBeLessThan(d.learning_curve[0].validation_mse);
    expect(d.curves.spot.grid.length).toBe(d.curves.spot.network_value.length);
    expect(d.errors.find((e) => e.set === "in_range")!.value_rmse).toBeLessThan(d.errors.find((e) => e.set === "spot_high")!.value_rmse);
  });

  it("inside the range: the value is close to rmql's, there is no warning, and seven derivatives are returned", async () => {
    const d = await fetchPrdcSurrogate({}, { baseUrl });
    expect(d.warnings).toEqual([]);
    expect(Math.abs(d.error.value_over_notional)).toBeLessThan(0.005);
    expect(d.error.value).toBeCloseTo(d.network.value - d.exact.value, 6);
    expect(d.derivatives.map((r) => r.order)).toEqual([1, 1, 1, 1, 2, 2, 2]);
    for (const r of d.derivatives) {
      expect(Number.isFinite(r.network) && Number.isFinite(r.exact)).toBe(true);
      expect(r.error).toBeCloseTo(r.network - r.exact, 6);
    }
    // the spot delta is positive for this note (a leveraged FX coupon) and the network agrees in sign
    expect(d.derivatives[0].exact).toBeGreaterThan(0);
    expect(d.derivatives[0].network).toBeGreaterThan(0);
    expect(d.response.request_id).toBeTruthy();
  });

  it("outside the range: answered with a warning, and the value is further from rmql's than inside", async () => {
    const inside = await fetchPrdcSurrogate({ spot: 150 }, { baseUrl });
    const outside = await fetchPrdcSurrogate({ spot: 220 }, { baseUrl });
    expect(outside.warnings.length).toBe(1);
    expect(outside.in_range.spot).toBe(false);
    expect(Math.abs(outside.error.value_over_notional)).toBeGreaterThan(Math.abs(inside.error.value_over_notional));
  });

  it("rejects an unknown field and values outside what rmql is asked to value", async () => {
    await expect(fetchPrdcSurrogate({ spot: 0 }, { baseUrl })).rejects.toMatchObject({ status: 400 });
    await expect(fetchPrdcSurrogate({ volatilityPct: 200 }, { baseUrl })).rejects.toMatchObject({ status: 400 });
    await expect(fetchPrdcSurrogate({ domesticShiftBp: 1000 }, { baseUrl })).rejects.toMatchObject({ status: 400 });
    await expect(fetchPrdcSurrogate({ foo: 1 } as never, { baseUrl })).rejects.toMatchObject({ status: 400 });
  });
});
