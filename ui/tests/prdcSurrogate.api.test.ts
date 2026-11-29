import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, inject, it } from "vitest";
import { fetchPrdcAd, fetchPrdcSurrogate, fetchPrdcSurrogateSummary } from "../src/api/prdcSurrogate";

// Chapter 12.5: a network that learned the three-factor PRDC value, against rmql's automatic differentiation. The saved results
// are the offline script's (server/scripts/cnn/train_prdc_surrogate.R). The checks are of structure and consistency, and of the
// qualitative claim of the chapter (inside the range the value is close; outside it is not), not of an exact error.

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const saved = JSON.parse(readFileSync(path.join(root, "..", "server", "data", "cnn", "prdc_surrogate_results.json"), "utf8")) as {
  settings: { range_low: number[]; range_high: number[] };
  errors: { set: string; value_rmse: number }[];
  gradient_check: Record<string, number>;
  differential: { gradient_check: Record<string, number>; errors: { set: string; value_rmse: number; fx_vega_relative: number }[] };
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

describe("training on the derivatives too (differential machine learning, chapter 12.5)", () => {
  it("the saved check of the derivative loss passes, and inside the range the vega and the value are better than with the value alone", async () => {
    expect(Math.max(...Object.values(saved.differential.gradient_check))).toBeLessThan(1e-6);
    const d = await fetchPrdcSurrogateSummary({ baseUrl });
    expect(d.differential.errors.map((e) => e.set)).toEqual(d.errors.map((e) => e.set));
    const inside = (rows: { set: string; value_rmse: number; fx_vega_relative: number }[]) => rows.find((e) => e.set === "in_range")!;
    expect(inside(d.differential.errors).value_rmse).toBeLessThan(inside(d.errors).value_rmse);
    expect(inside(d.differential.errors).fx_vega_relative).toBeLessThan(inside(d.errors).fx_vega_relative);
    expect(d.curves.spot.differential_value.length).toBe(d.curves.spot.grid.length);
  });

  it("the request returns both networks beside rmql, row by row", async () => {
    const d = await fetchPrdcSurrogate({}, { baseUrl });
    expect(Number.isFinite(d.differential.value)).toBe(true);
    expect(d.error.differential_value).toBeCloseTo(d.differential.value - d.exact.value, 6);
    for (const r of d.derivatives) {
      expect(r.differential_error).toBeCloseTo(r.differential - r.exact, 6);
      expect(Number.isFinite(r.differential)).toBe(true);
    }
  });
});

describe("automatic differentiation on the same four inputs (chapter 12.5)", () => {
  it("one valuation gives seven derivatives; the finite differences agree with the first-order ones", async () => {
    const d = await fetchPrdcAd({}, { baseUrl });
    expect(d.derivatives.map((r) => r.order)).toEqual([1, 1, 1, 1, 2, 2, 2]);
    for (const r of d.derivatives.filter((x) => x.order === 1)) {
      expect(r.finite_difference).not.toBeNull();
      expect(Math.abs(r.finite_difference! - r.automatic_differentiation) / Math.abs(r.automatic_differentiation)).toBeLessThan(1e-4);
    }
    for (const r of d.derivatives.filter((x) => x.order === 2)) expect(r.finite_difference).toBeNull();
    expect(d.cost.automatic_differentiation.valuations).toBe(1);
    expect(d.cost.finite_difference.valuations).toBe(8);
    expect(d.in_range).toBe(true);
    expect(d.response.request_id).toBeTruthy();
  });

  it("its derivatives are the ones the network is compared with, and it rejects out-of-range requests", async () => {
    const ad = await fetchPrdcAd({ spot: 140, volatilityPct: 10 }, { baseUrl });
    const sg = await fetchPrdcSurrogate({ spot: 140, volatilityPct: 10 }, { baseUrl });
    ad.derivatives.forEach((r, i) => {
      expect(r.automatic_differentiation).toBeCloseTo(sg.derivatives[i].exact, 4);
      expect(r.network).toBeCloseTo(sg.derivatives[i].network, 4);
    });
    await expect(fetchPrdcAd({ spot: 0 }, { baseUrl })).rejects.toMatchObject({ status: 400 });
  });
});
