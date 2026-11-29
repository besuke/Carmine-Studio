# Chapter 12.5: a fully connected network that learned the present value of the three-factor PRDC, against automatic differentiation.
# It was trained offline by server/scripts/cnn/train_prdc_surrogate.R (which wrote server/data/cnn/prdc_surrogate_results.json);
# nothing is trained here. The server runs the network forward from the saved weights, takes its derivatives with respect to the
# input (the backward pass of 11.3) and sets them against rmql's: one valuation of compute_prdc_three_factor_value returns the value,
# the first derivatives and, with second_order = "full", the second derivatives, all by automatic differentiation. Needs
# lookback_model.R (the checks), prdc_risk_model.R and prdc_three_factor_model.R (the note and the valuation), loaded before this file.
#
# POST /api/cnn/prdc-surrogate  {"spot": 150, "volatilityPct": 12, "domesticShiftBp": 0, "foreignShiftBp": 0}
# GET  /api/cnn/prdc-summary    the saved training results (without the weights): the learning curve, the errors inside and outside
#                               the training range, the curve along the spot
# A request outside the training range is answered (with a warning), not refused: the page is to show what happens there.

PS_RESULTS_FILE <- file.path(script_dir, "data", "cnn", "prdc_surrogate_results.json")
PS_CACHE <- new.env()

ps_results <- function() {
  if (!is.null(PS_CACHE$results)) return(PS_CACHE$results)
  if (!file.exists(PS_RESULTS_FILE)) stop("server/data/cnn/prdc_surrogate_results.json がありません。Rscript server/scripts/cnn/train_prdc_surrogate.R で作ってください。")
  r <- jsonlite::fromJSON(PS_RESULTS_FILE, simplifyVector = TRUE)
  w <- r$weights
  as_net <- function(w) list(w1 = as.matrix(w$w1), b1 = as.numeric(w$b1), w2 = as.matrix(w$w2), b2 = as.numeric(w$b2), w3 = matrix(as.numeric(w$w3), ncol = 1L), b3 = as.numeric(w$b3))
  PS_CACHE$net <- as_net(w)
  PS_CACHE$net_d <- as_net(r$differential$weights)   # the same network trained on the value and the derivatives (differential machine learning)
  lo <- as.numeric(r$settings$range_low); hi <- as.numeric(r$settings$range_high)
  PS_CACHE$lo <- lo; PS_CACHE$hi <- hi; PS_CACHE$mid <- (lo + hi) / 2; PS_CACHE$half <- (hi - lo) / 2
  PS_CACHE$mean <- r$settings$output_mean; PS_CACHE$sd <- r$settings$output_sd; PS_CACHE$notional <- r$settings$notional
  PS_CACHE$rho <- unlist(r$settings$correlation[c("domesticForeign", "domesticFx", "foreignFx")], use.names = FALSE)
  PS_CACHE$results <- r
  r
}

# The network's value (in yen) and its gradient (per unit of each of the four inputs) at x = (spot, volatility, domestic shift, foreign shift).
ps_net <- function(x, n = PS_CACHE$net) {
  half <- PS_CACHE$half
  u <- matrix((x - PS_CACHE$mid) / half, 1L)
  a1 <- tanh(u %*% n$w1 + n$b1)
  a2 <- tanh(a1 %*% n$w2 + n$b2)
  y <- as.numeric(a2 %*% n$w3) + n$b3
  dz2 <- t(n$w3) * (1 - a2^2)
  dz1 <- (dz2 %*% t(n$w2)) * (1 - a1^2)
  scale <- PS_CACHE$sd * PS_CACHE$notional
  list(value = (y * PS_CACHE$sd + PS_CACHE$mean) * PS_CACHE$notional, gradient = as.numeric(dz1 %*% t(n$w1)) / half * scale)
}

# The second derivatives of the network: the central difference of its own (exact) gradient, which is the derivative of the backward pass.
ps_net_second <- function(x, n = PS_CACHE$net) {
  h <- 1e-4 * PS_CACHE$half
  column <- function(j) {
    up <- x; dn <- x; up[j] <- up[j] + h[j]; dn[j] <- dn[j] - h[j]
    (ps_net(up, n)$gradient - ps_net(dn, n)$gradient) / (2 * h[j])
  }
  list(spot = column(1)[1], vanna = column(1)[2], volga = column(2)[2])
}

prdc_surrogate_compute <- function(body = list()) {
  if (!is.list(body)) p16_bad("本文は JSON のオブジェクトにしてください")
  p16_unknown(body, c("spot", "volatilityPct", "domesticShiftBp", "foreignShiftBp"))
  spot <- p16_num(body$spot, "FXスポット（円）", 50, 400, 150)
  vol <- p16_num(body$volatilityPct, "FXボラティリティ（%）", 1, 80, 12) / 100
  dshift <- p16_num(body$domesticShiftBp, "円金利のシフト（bp）", -500, 500, 0) / 1e4
  fshift <- p16_num(body$foreignShiftBp, "外貨金利のシフト（bp）", -500, 500, 0) / 1e4
  ps_results()
  x <- c(spot, vol, dshift, fshift)
  labels <- c("FXスポット", "FXボラティリティ", "円金利のシフト", "外貨金利のシフト")
  inside <- x >= PS_CACHE$lo - 1e-12 & x <= PS_CACHE$hi + 1e-12
  shown <- function(j, v) if (j == 1L) sprintf("%.0f 円", v) else if (j == 2L) sprintf("%.0f%%", 100 * v) else sprintf("%+.0f bp", 1e4 * v)
  fmt_range <- function(j) paste0(shown(j, PS_CACHE$lo[j]), "〜", shown(j, PS_CACHE$hi[j]))
  warnings <- vapply(which(!inside), \(j) sprintf("%s = %s は学習範囲（%s）の外です。ネットワークの値と微分は、外挿で、信用できません。", labels[j], shown(j, x[j]), fmt_range(j)), "")

  net <- ps_net(x); net2 <- ps_net_second(x)
  netd <- ps_net(x, PS_CACHE$net_d); netd2 <- ps_net_second(x, PS_CACHE$net_d)
  base <- p16_rmql(p3_value(spot, vol, PS_CACHE$rho, domestic_shift = dshift, foreign_shift = fshift, second_order = "full"))
  s <- base$sensitivity; at <- function(p) s$d_npv[s$parameter == p]; cs <- base$curve_sensitivity
  d2 <- p3_pairs(base$second_order)
  exact_g <- c(at("spot"), at("fx_volatility"), sum(cs$npv_per_bp[cs$curve == "domestic"]) * 1e4, sum(cs$npv_per_bp[cs$curve == "foreign"]) * 1e4)
  exact_2 <- c(p3_h(d2, "spot", "spot"), p3_h(d2, "spot", "fx_volatility"), p3_h(d2, "fx_volatility", "fx_volatility"))
  net_2 <- c(net2$spot, net2$vanna, net2$volga)
  netd_2 <- c(netd2$spot, netd2$vanna, netd2$volga)

  # (name, unit, per-unit factor to the displayed unit, the network's number, rmql's number)
  rows <- list(
    list("デルタ（FXスポット）", "円／（FX 1円）", 1, net$gradient[1], exact_g[1], netd$gradient[1]),
    list("ベガ（FXボラティリティ）", "円／（ボラ 1%）", 0.01, net$gradient[2], exact_g[2], netd$gradient[2]),
    list("円金利 DV01（平行）", "円／（1bp）", 1e-4, net$gradient[3], exact_g[3], netd$gradient[3]),
    list("外貨金利 DV01（平行）", "円／（1bp）", 1e-4, net$gradient[4], exact_g[4], netd$gradient[4]),
    list("ガンマ", "円／（FX 1円）²", 1, net_2[1], exact_2[1], netd_2[1]),
    list("Vanna", "円／（FX 1円 × ボラ 1%）", 0.01, net_2[2], exact_2[2], netd_2[2]),
    list("ボルガ", "円／（ボラ 1%）²", 1e-4, net_2[3], exact_2[3], netd_2[3]))
  order <- c(rep(1L, 4), rep(2L, 3))
  derivatives <- lapply(seq_along(rows), \(i) {
    r <- rows[[i]]
    rel <- function(v) if (abs(r[[5]]) > 0) (v - r[[5]]) / abs(r[[5]]) else NA_real_
    list(item = r[[1]], unit = r[[2]], order = order[i], network = r[[4]] * r[[3]], exact = r[[5]] * r[[3]],
         error = (r[[4]] - r[[5]]) * r[[3]], relative = rel(r[[4]]),
         differential = r[[6]] * r[[3]], differential_error = (r[[6]] - r[[5]]) * r[[3]], differential_relative = rel(r[[6]]))
  })
  exact_value <- base$summary$value
  list(
    inputs = list(spot = spot, volatilityPct = 100 * vol, domesticShiftBp = 1e4 * dshift, foreignShiftBp = 1e4 * fshift),
    network = list(value = net$value),
    differential = list(value = netd$value),
    exact = list(value = exact_value),
    error = list(value = net$value - exact_value, value_relative = (net$value - exact_value) / exact_value, value_over_notional = (net$value - exact_value) / PS_CACHE$notional,
                 differential_value = netd$value - exact_value, differential_value_relative = (netd$value - exact_value) / exact_value),
    derivatives = derivatives,
    in_range = stats::setNames(as.list(inside), c("spot", "fx_volatility", "domestic_shift", "foreign_shift")),
    warnings = as.list(unname(warnings)),
    training_range = list(low = PS_CACHE$lo, high = PS_CACHE$hi),
    conventions = list(
      network = "入力は FXスポット、FXボラティリティ、円と外貨のゼロ金利の平行シフトの 4 つ、出力は PV を想定元本（1億円）で割った値。全結合 4-32-32-1、tanh。学習したのは PV だけで、微分は教師に使っていない",
      differential = "同じネットワークを、同じ初期値・同じデータで、PV と 4 つの 1 階微分（rmql の自動微分）の両方に合わせて学習したもの（Differential ML）。2 階微分は学習に使っていない",
      network_derivative = "ネットワークの 1 階微分は、入力に対するバックワードパス（11.3 の連鎖律）。2 階微分は、その勾配の中心差分",
      exact = "rmql の三因子 PRDC の閉じた式。1 階微分は 1 回の評価での自動微分、2 階微分は second_order = 'full'",
      note = "相関（円×外貨 0.3、円×FX −0.2、外貨×FX 0.4）、モデル、債券は第15章の PRDC と同じ"
    )
  )
}

prdc_surrogate_summary <- function() {
  r <- ps_results()
  r$weights <- NULL
  r$engine <- paste("rmql", as.character(utils::packageVersion("rmql")))
  r
}

# The same four inputs, valued by rmql with automatic differentiation: the value, the four first derivatives and the three second
# derivatives of one valuation (second_order = "full"), set against central differences of the value alone (8 valuations for the
# first derivatives) and against the network. The times are the wall-clock times of each route on this server (one run each).
#
# POST /api/cnn/prdc-ad  {"spot": 150, "volatilityPct": 12, "domesticShiftBp": 0, "foreignShiftBp": 0}
PS_STEPS <- c(spot = 1.5e-2, volatility = 1e-4, domestic = 1e-5, foreign = 1e-5)   # the widths of the central differences

prdc_ad_compute <- function(body = list()) {
  if (!is.list(body)) p16_bad("本文は JSON のオブジェクトにしてください")
  p16_unknown(body, c("spot", "volatilityPct", "domesticShiftBp", "foreignShiftBp"))
  spot <- p16_num(body$spot, "FXスポット（円）", 50, 400, 150)
  vol <- p16_num(body$volatilityPct, "FXボラティリティ（%）", 1, 80, 12) / 100
  dshift <- p16_num(body$domesticShiftBp, "円金利のシフト（bp）", -500, 500, 0) / 1e4
  fshift <- p16_num(body$foreignShiftBp, "外貨金利のシフト（bp）", -500, 500, 0) / 1e4
  ps_results()
  x <- c(spot, vol, dshift, fshift)
  rho <- PS_CACHE$rho

  secs <- function(t0) as.numeric(difftime(Sys.time(), t0, units = "secs"))
  t0 <- Sys.time()
  base <- p16_rmql(p3_value(spot, vol, rho, domestic_shift = dshift, foreign_shift = fshift, second_order = "full"))
  t_ad <- secs(t0)
  s <- base$sensitivity; at <- function(p) s$d_npv[s$parameter == p]; cs <- base$curve_sensitivity
  d2 <- p3_pairs(base$second_order)
  ad1 <- c(at("spot"), at("fx_volatility"), sum(cs$npv_per_bp[cs$curve == "domestic"]) * 1e4, sum(cs$npv_per_bp[cs$curve == "foreign"]) * 1e4)
  ad2 <- c(p3_h(d2, "spot", "spot"), p3_h(d2, "spot", "fx_volatility"), p3_h(d2, "fx_volatility", "fx_volatility"))

  value_at <- function(y) p3_npv(y[1], y[2], rho, domestic_shift = y[3], foreign_shift = y[4])
  t0 <- Sys.time()
  fd1 <- p16_rmql(vapply(1:4, \(j) {
    up <- x; dn <- x; up[j] <- up[j] + PS_STEPS[j]; dn[j] <- dn[j] - PS_STEPS[j]
    (value_at(up) - value_at(dn)) / (2 * PS_STEPS[j])
  }, 0))
  t_fd <- secs(t0)
  t0 <- Sys.time()
  net <- ps_net(x); net2 <- ps_net_second(x)
  t_net <- secs(t0)

  rows <- list(   # name, unit, factor to the displayed unit, AD, finite difference, network
    list("デルタ（FXスポット）", "円／（FX 1円）", 1, ad1[1], fd1[1], net$gradient[1]),
    list("ベガ（FXボラティリティ）", "円／（ボラ 1%）", 0.01, ad1[2], fd1[2], net$gradient[2]),
    list("円金利 DV01（平行）", "円／（1bp）", 1e-4, ad1[3], fd1[3], net$gradient[3]),
    list("外貨金利 DV01（平行）", "円／（1bp）", 1e-4, ad1[4], fd1[4], net$gradient[4]),
    list("ガンマ", "円／（FX 1円）²", 1, ad2[1], NA_real_, net2$spot),
    list("Vanna", "円／（FX 1円 × ボラ 1%）", 0.01, ad2[2], NA_real_, net2$vanna),
    list("ボルガ", "円／（ボラ 1%）²", 1e-4, ad2[3], NA_real_, net2$volga))
  nul <- function(v) if (is.na(v)) NULL else v
  derivatives <- lapply(seq_along(rows), \(i) {
    r <- rows[[i]]
    list(item = r[[1]], unit = r[[2]], order = if (i <= 4) 1L else 2L, automatic_differentiation = r[[4]] * r[[3]],
         finite_difference = nul(r[[5]] * r[[3]]), network = r[[6]] * r[[3]])
  })
  inside <- x >= PS_CACHE$lo - 1e-12 & x <= PS_CACHE$hi + 1e-12
  list(
    inputs = list(spot = spot, volatilityPct = 100 * vol, domesticShiftBp = 1e4 * dshift, foreignShiftBp = 1e4 * fshift),
    value = base$summary$value,
    derivatives = derivatives,
    cost = list(
      automatic_differentiation = list(valuations = 1L, seconds = t_ad, note = "1 回の評価で、PV、4 つの 1 階微分、3 つの 2 階微分"),
      finite_difference = list(valuations = 8L, seconds = t_fd, note = "4 つの 1 階微分だけ。各変数を上下に動かす中心差分で 8 回の評価。2 階微分はさらに評価が要る"),
      network = list(valuations = 0L, seconds = t_net, note = "学習済みの重みでの計算。学習に別途 100 秒ほど")),
    in_range = all(inside),
    conventions = list(
      automatic_differentiation = "rmql の三因子 PRDC の閉じた式。1 階微分は 1 回の評価での自動微分、2 階微分は second_order = 'full'",
      finite_difference = "PV だけを使った中心差分（幅：スポット 0.015 円、ボラ 0.01%、金利 0.1bp）",
      seconds = "所要時間はこのサーバーでの 1 回分の実測（回ごとにばらつく）"))
}
