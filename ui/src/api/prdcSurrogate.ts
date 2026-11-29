import { newRequestId } from "./client";
import type { ResponseStamp } from "./asw";
import { call, post, type Options } from "./p16";

// Chapter 12.5: a network that learned the three-factor PRDC value (server/R/prdc_surrogate_model.R). It was trained offline
// (server/scripts/cnn/train_prdc_surrogate.R); the server runs it forward, takes its derivatives and sets them against rmql's
// automatic differentiation.

export interface PrdcSurrogateRequest { spot?: number; volatilityPct?: number; domesticShiftBp?: number; foreignShiftBp?: number }
export type PrdcSurrogateInput = "spot" | "fx_volatility" | "domestic_shift" | "foreign_shift";
export interface PrdcDerivativeRow {
  item: string; unit: string; order: 1 | 2; network: number; exact: number; error: number; relative: number | null;
  /** the network trained on the value and the derivatives (differential machine learning) */
  differential: number; differential_error: number; differential_relative: number | null;
}
export interface PrdcSurrogateResponse {
  inputs: { spot: number; volatilityPct: number; domesticShiftBp: number; foreignShiftBp: number };
  network: { value: number };
  differential: { value: number };
  exact: { value: number };
  error: { value: number; value_relative: number; value_over_notional: number; differential_value: number; differential_value_relative: number };
  derivatives: PrdcDerivativeRow[];
  in_range: Record<PrdcSurrogateInput, boolean>;
  warnings: string[];
  training_range: { low: number[]; high: number[] };
  conventions: { network: string; differential: string; network_derivative: string; exact: string; note: string };
  response: ResponseStamp;
}

export interface PrdcErrorRow {
  set: string; label: string; n: number; value_rmse: number; value_max_abs: number; value_mean: number;
  spot_delta_relative: number; fx_vega_relative: number; domestic_dv01_relative: number; foreign_dv01_relative: number;
}
export interface PrdcSurrogateSummary {
  meta: { script: string; rmql_version: string; generated: string; seed: number; r_version: string; platform: string; training_seconds: number; teacher_seconds: number };
  settings: { inputs: string[]; range_low: number[]; range_high: number[]; hidden: number; activation: string; epochs: number; optimizer: string; learning_rate: number; n_train: number; n_validation: number; n_test: number; notional: number };
  gradient_check: Record<string, number>;
  learning_curve: { epoch: number; train_mse: number; validation_mse: number }[];
  errors: PrdcErrorRow[];
  curves: { spot: { grid: number[]; exact_value: number[]; network_value: number[]; exact_delta: number[]; network_delta: number[]; differential_value: number[]; differential_delta: number[] } };
  differential: { description: string; training_seconds: number; errors: PrdcErrorRow[]; learning_curve: { epoch: number; train_mse: number; validation_mse: number; train_derivative: number; validation_derivative: number }[] };
  engine: string;
  response: ResponseStamp;
}

export const fetchPrdcSurrogate = (request: PrdcSurrogateRequest, options: Options = {}) => post<PrdcSurrogateResponse>("/api/cnn/prdc-surrogate", request, options);
export function fetchPrdcSurrogateSummary(options: Options = {}): Promise<PrdcSurrogateSummary> {
  return call<PrdcSurrogateSummary>("/api/cnn/prdc-summary", { method: "GET" }, options.requestId ?? newRequestId(), options);
}

// The same four inputs valued by rmql with automatic differentiation, against finite differences and the network (POST /api/cnn/prdc-ad).
export interface PrdcAdRow { item: string; unit: string; order: 1 | 2; automatic_differentiation: number; finite_difference: number | null; network: number }
export interface PrdcAdCost { valuations: number; seconds: number; note: string }
export interface PrdcAdResponse {
  inputs: { spot: number; volatilityPct: number; domesticShiftBp: number; foreignShiftBp: number };
  value: number;
  derivatives: PrdcAdRow[];
  cost: { automatic_differentiation: PrdcAdCost; finite_difference: PrdcAdCost; network: PrdcAdCost };
  in_range: boolean;
  conventions: { automatic_differentiation: string; finite_difference: string; seconds: string };
  response: ResponseStamp;
}
export const fetchPrdcAd = (request: PrdcSurrogateRequest, options: Options = {}) => post<PrdcAdResponse>("/api/cnn/prdc-ad", request, options);
