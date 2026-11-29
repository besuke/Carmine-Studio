import { useEffect, useState } from "react";
import { ApiError } from "../../api/client";
import { fetchPrdcAd, fetchPrdcSurrogate, fetchPrdcSurrogateSummary, type PrdcSurrogateRequest, type PrdcSurrogateSummary } from "../../api/prdcSurrogate";
import { LineChart } from "../LineChart";
import { CallState, Num, Status, Tag, Tile, sign, useCall } from "../p16Common";

// Chapter 12.5: a fully connected network that learned the three-factor PRDC value, against rmql's automatic differentiation.
// The training was done offline; the server runs the network forward and takes its derivatives (the backward pass of 11.3).
// The page sets the network's value and derivatives against rmql's, inside and outside the range it was trained on.

const DATE = "2026-11-02";
const sci = (x: number) => x.toExponential(2);
const yen = (x: number) => Math.round(x).toLocaleString("ja-JP");
const percent = (x: number | null) => (x === null ? "—" : `${x >= 0 ? "+" : "−"}${Math.abs(100 * x).toFixed(1)}%`);

let summaryPromise: Promise<PrdcSurrogateSummary> | null = null;
function usePrdcSummary(): { data: PrdcSurrogateSummary | null; error: string | null } {
  const [state, setState] = useState<{ data: PrdcSurrogateSummary | null; error: string | null }>({ data: null, error: null });
  useEffect(() => {
    summaryPromise ??= fetchPrdcSurrogateSummary();
    let alive = true;
    summaryPromise.then((data) => alive && setState({ data, error: null })).catch((e: unknown) => {
      summaryPromise = null;
      if (alive) setState({ data: null, error: e instanceof ApiError ? e.message : String(e) });
    });
    return () => { alive = false; };
  }, []);
  return state;
}

/** One point of the four inputs: the network's value and derivatives against rmql's automatic differentiation. */
export function PrdcSurrogateLive() {
  const [spot, setSpot] = useState(150);
  const [vol, setVol] = useState(12);
  const [dshift, setDshift] = useState(0);
  const [fshift, setFshift] = useState(0);
  const request: PrdcSurrogateRequest = { spot, volatilityPct: vol, domesticShiftBp: dshift, foreignShiftBp: fshift };
  const call = useCall(request, (r, o) => fetchPrdcSurrogate(r, o));
  const d = call.data;
  return (
    <>
      <div className="controls" role="group" aria-label="学習したネットワークの入力" data-section="prdc-surrogate">
        <Num label="FXスポット（円）" value={spot} min={50} max={400} step={5} onChange={setSpot} width="5em" />
        <Num label="FXボラティリティ（%）" value={vol} min={1} max={80} step={1} onChange={setVol} width="5em" />
        <Num label="円金利のシフト（bp）" value={dshift} min={-500} max={500} step={10} onChange={setDshift} width="5em" />
        <Num label="外貨金利のシフト（bp）" value={fshift} min={-500} max={500} step={10} onChange={setFshift} width="5em" />
        <CallState call={call} />
      </div>
      <Status call={call} label={d ? "学習はオフラインで実施済み。ネットワークの値と微分は、保存した重みからの計算（R）、基準は rmql の自動微分" : ""} />
      {d ? (
        <>
          {d.warnings.length ? (
            <div className="banner warn" role="status" data-testid="prdc-warning">{d.warnings.map((w) => <div key={w}>{w}</div>)}</div>
          ) : null}
          <div className="tiles">
            <Tile emphasis label="ネットワークの PV（円）" value={yen(d.network.value)} testId="prdc-network-value" note={`rmql の PV ${yen(d.exact.value)}`} />
            <Tile label="PV の誤差（ネットワーク − rmql）" value={`${d.error.value >= 0 ? "+" : "−"}${yen(Math.abs(d.error.value))}`} testId="prdc-value-error" note={`相対 ${sign(100 * d.error.value_relative, 3)}%、想定元本に対し ${sign(100 * d.error.value_over_notional, 3)}%`} />
            <Tile label="PV の誤差（差分学習のネットワーク − rmql）" value={`${d.error.differential_value >= 0 ? "+" : "−"}${yen(Math.abs(d.error.differential_value))}`} testId="prdc-differential-error" note={`相対 ${sign(100 * d.error.differential_value_relative, 3)}%`} />
          </div>
          <div className="table-wrap">
            <table className="data">
              <caption>微分：rmql の自動微分と、2 つのネットワーク（バックワード）</caption>
              <thead><tr><th scope="col">項目</th><th scope="col">単位</th><th scope="col" className="num">rmql（自動微分）</th><th scope="col" className="num">PV だけ学習</th><th scope="col" className="num">相対誤差</th><th scope="col" className="num">差分学習</th><th scope="col" className="num">相対誤差</th></tr></thead>
              <tbody>
                {d.derivatives.map((r) => (
                  <tr key={r.item} data-testid={`prdc-derivative-${r.order}`}>
                    <th scope="row">{r.item}</th><td>{r.unit}</td><td className="num">{yen(r.exact)}</td><td className="num">{yen(r.network)}</td><td className="num">{percent(r.relative)}</td><td className="num">{yen(r.differential)}</td><td className="num">{percent(r.differential_relative)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          <p className="note">{d.conventions.network}。{d.conventions.differential}。{d.conventions.network_derivative}。　<Tag id={d.response.request_id} /></p>
        </>
      ) : null}
    </>
  );
}

/** The saved results: the learning curve, the curve along the spot, and the errors in and out of the range. */
export function PrdcSurrogateResults() {
  const { data: d, error } = usePrdcSummary();
  if (error) return <div className="banner error" role="alert"><strong>R APIの応答を受け取れませんでした。</strong> {error}</div>;
  if (!d) return <p className="muted">計算中…</p>;
  const lo = d.settings.range_low, hi = d.settings.range_high;
  const c = d.curves.spot;
  const pts = (ys: number[]) => c.grid.map((x, i) => ({ x, y: ys[i], date: DATE }));
  const xTicks = [100, 150, 200].map((x) => ({ x, label: String(x) }));
  const lc = d.learning_curve;
  const lcTicks = [0, 2000, 4000, 6000].map((x) => ({ x, label: String(x) }));
  const rel = (x: number) => `${(100 * x).toFixed(1)}%`;
  return (
    <>
      <p className="note">学習：{d.settings.n_train.toLocaleString("ja-JP")} 点（rmql の評価が教師）、検証 {d.settings.n_validation.toLocaleString("ja-JP")} 点、全結合 4-{d.settings.hidden}-{d.settings.hidden}-1（{d.settings.activation}）、{d.settings.optimizer}、{d.settings.epochs.toLocaleString("ja-JP")} エポック、乱数の種 {d.meta.seed}（{d.meta.generated.slice(0, 10)}）。
        差分学習のネットワークは、同じ初期値・同じデータで、PV と 4 つの 1 階微分に合わせて学習した（学習 {d.differential.training_seconds.toFixed(0)} 秒）。教師データの作成（{(d.settings.n_train + d.settings.n_validation + d.settings.n_test).toLocaleString("ja-JP")} 回の評価）に {d.meta.teacher_seconds.toFixed(0)} 秒、学習に {d.meta.training_seconds.toFixed(0)} 秒。
        勾配の数値チェック（解析的な勾配と中心差分の差、最大の成分に対する比）の最大は {sci(Math.max(...Object.values(d.gradient_check)))} でした。</p>
      <LineChart title="学習曲線（平均二乗誤差、標準化した PV の単位）" origin={DATE} xMin={0} xMax={d.settings.epochs} xTicks={lcTicks} xLabel="エポック" yLabel="MSE"
        series={[
          { key: "tr", label: "学習", color: "var(--series-1)", points: lc.map((r) => ({ x: r.epoch, y: Math.log10(r.train_mse), date: DATE })) },
          { key: "va", label: "検証", color: "var(--series-2)", dashed: true, points: lc.map((r) => ({ x: r.epoch, y: Math.log10(r.validation_mse), date: DATE })) },
        ]}
        formatY={(y) => `1e${y.toFixed(1)}`} formatTick={(y) => `1e${y.toFixed(0)}`} />
      <LineChart title={`PV（想定元本に対する比）をスポットに対して：学習範囲は ${lo[0]}〜${hi[0]} 円。範囲の外で、ネットワークは rmql から離れる`} origin={DATE} xMin={90} xMax={220} xTicks={xTicks} xLabel="FXスポット（円）" yLabel="PV / 想定元本"
        series={[
          { key: "ex", label: "rmql", color: "var(--text)", points: pts(c.exact_value) },
          { key: "nn", label: "PV だけ学習", color: "var(--series-1)", dashed: true, points: pts(c.network_value) },
          { key: "dm", label: "差分学習", color: "var(--series-3)", dashed: true, points: pts(c.differential_value) },
        ]}
        markers={[{ x: lo[0], label: "学習範囲の下限" }, { x: hi[0], label: "学習範囲の上限" }]}
        formatY={(y) => y.toFixed(3)} formatTick={(y) => y.toFixed(2)} footer={<span className="muted">他の入力は、FX ボラティリティ 12%、金利のシフトなし</span>} />
      <LineChart title="スポットのデルタ：ネットワークの入力に対する微分（バックワード）と、rmql の自動微分" origin={DATE} xMin={90} xMax={220} xTicks={xTicks} xLabel="FXスポット（円）" yLabel="デルタ / 想定元本"
        series={[
          { key: "ex", label: "rmql（自動微分）", color: "var(--text)", points: pts(c.exact_delta) },
          { key: "nn", label: "PV だけ学習のデルタ", color: "var(--series-2)", dashed: true, points: pts(c.network_delta) },
          { key: "dm", label: "差分学習のデルタ", color: "var(--series-3)", dashed: true, points: pts(c.differential_delta) },
        ]}
        markers={[{ x: lo[0], label: "学習範囲の下限" }, { x: hi[0], label: "学習範囲の上限" }]}
        formatY={(y) => y.toExponential(1)} formatTick={(y) => y.toExponential(1)} />
      <div className="table-wrap">
        <table className="data">
          <caption>誤差。PV は想定元本に対する比の RMSE、微分は rmql の自動微分に対する RMSE の相対値。範囲の中は検証に使っていない {d.settings.n_test.toLocaleString("ja-JP")} 点、外は 1 つの入力だけ範囲を外した 300 点</caption>
          <thead><tr><th scope="col">集合</th><th scope="col">学習</th><th scope="col" className="num">PV の RMSE</th><th scope="col" className="num">デルタ</th><th scope="col" className="num">ベガ</th><th scope="col" className="num">円金利 DV01</th><th scope="col" className="num">外貨金利 DV01</th></tr></thead>
          <tbody>{d.errors.flatMap((e, i) => [[e, "PV だけ"], [d.differential.errors[i], "差分学習"]] as const).map(([e, kind], k) => <tr key={`${e.set}-${kind}`} data-testid={`prdc-error-${kind === "PV だけ" ? "value" : "differential"}`}>{k % 2 === 0 ? <th scope="row" rowSpan={2}>{e.label}</th> : null}<td>{kind}</td><td className="num">{sci(e.value_rmse)}</td><td className="num">{rel(e.spot_delta_relative)}</td><td className="num">{rel(e.fx_vega_relative)}</td><td className="num">{rel(e.domestic_dv01_relative)}</td><td className="num">{rel(e.foreign_dv01_relative)}</td></tr>)}</tbody>
        </table>
      </div>
    </>
  );
}

/** The same four inputs valued by rmql with automatic differentiation: the derivatives, the number of valuations and the time of each route. */
export function PrdcAdLive() {
  const [spot, setSpot] = useState(150);
  const [vol, setVol] = useState(12);
  const [dshift, setDshift] = useState(0);
  const [fshift, setFshift] = useState(0);
  const request: PrdcSurrogateRequest = { spot, volatilityPct: vol, domesticShiftBp: dshift, foreignShiftBp: fshift };
  const call = useCall(request, (r, o) => fetchPrdcAd(r, o));
  const d = call.data;
  const ms = (x: number) => `${(1000 * x).toFixed(0)} ms`;
  return (
    <>
      <div className="controls" role="group" aria-label="自動微分の入力" data-section="prdc-ad">
        <Num label="FXスポット（円）" value={spot} min={50} max={400} step={5} onChange={setSpot} width="5em" />
        <Num label="FXボラティリティ（%）" value={vol} min={1} max={80} step={1} onChange={setVol} width="5em" />
        <Num label="円金利のシフト（bp）" value={dshift} min={-500} max={500} step={10} onChange={setDshift} width="5em" />
        <Num label="外貨金利のシフト（bp）" value={fshift} min={-500} max={500} step={10} onChange={setFshift} width="5em" />
        <CallState call={call} />
      </div>
      <Status call={call} label={d ? "rmql の自動微分（1 回の評価）、有限差分（PV だけを 8 回）、学習済みのネットワークの 3 通りを並べる" : ""} />
      {d ? (
        <>
          <div className="tiles">
            <Tile emphasis label="PV（円）" value={yen(d.value)} testId="prdc-ad-value" />
            <Tile label="自動微分" value={`${d.cost.automatic_differentiation.valuations} 回 / ${ms(d.cost.automatic_differentiation.seconds)}`} testId="prdc-ad-cost" note={d.cost.automatic_differentiation.note} />
            <Tile label="有限差分" value={`${d.cost.finite_difference.valuations} 回 / ${ms(d.cost.finite_difference.seconds)}`} testId="prdc-fd-cost" note={d.cost.finite_difference.note} />
            <Tile label="ネットワーク" value={ms(d.cost.network.seconds)} testId="prdc-net-cost" note={d.cost.network.note} />
          </div>
          <div className="table-wrap">
            <table className="data">
              <caption>微分：rmql の自動微分、有限差分、ネットワーク</caption>
              <thead><tr><th scope="col">項目</th><th scope="col">単位</th><th scope="col" className="num">自動微分</th><th scope="col" className="num">有限差分</th><th scope="col" className="num">ネットワーク</th></tr></thead>
              <tbody>
                {d.derivatives.map((r) => (
                  <tr key={r.item} data-testid={`prdc-ad-derivative-${r.order}`}>
                    <th scope="row">{r.item}</th><td>{r.unit}</td><td className="num">{yen(r.automatic_differentiation)}</td>
                    <td className="num">{r.finite_difference === null ? "—" : yen(r.finite_difference)}</td><td className="num">{yen(r.network)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          <p className="note">{d.conventions.automatic_differentiation}。{d.conventions.finite_difference}。{d.conventions.seconds}。　<Tag id={d.response.request_id} /></p>
        </>
      ) : null}
    </>
  );
}
