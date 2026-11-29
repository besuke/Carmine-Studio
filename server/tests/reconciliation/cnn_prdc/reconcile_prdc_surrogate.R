# Reconcile chapter 12.5 (a network that learned the present value of the three-factor PRDC). The network is an approximation, so what is
# reconciled is not its closeness to rmql (that is the result, recorded in the saved training results) but the machinery:
#   - the teacher: rmql's first derivatives by automatic differentiation against central differences of the value alone (spot, FX
#     volatility, the parallel shift of each curve), and rmql's gamma against a three-point difference,
#   - the server's forward pass against a per-row forward written here from the saved weights,
#   - the server's backward pass (the derivative with respect to the input) against central differences of the forward pass,
#   - the network's second derivatives (the difference of its own gradient) against three-point differences of its value,
#   - the API's own derivatives table against the pieces above,
#   - the error on fresh points inside the training range against the error recorded at training (same order of size).
# All inputs are synthetic (the note and the three correlations are those of chapter 15).
#
#   npm run reconcile:prdc-surrogate

suppressPackageStartupMessages(library(rmql))
lab <- "C:/AnalyticFin/Projects/Carmine-Studio"
out_dir <- file.path(lab, "server/tests/reconciliation/cnn_prdc")
dir.create(file.path(out_dir, "results"), showWarnings = FALSE, recursive = TRUE)
script_dir <- file.path(lab, "server")
source(file.path(script_dir, "R", "lookback_model.R"))
source(file.path(script_dir, "R", "prdc_risk_model.R"))
source(file.path(script_dir, "R", "prdc_three_factor_model.R"))
source(file.path(script_dir, "R", "prdc_surrogate_model.R"))
set.seed(20261129)
r <- ps_results()
lo <- PS_CACHE$lo; hi <- PS_CACHE$hi; mid <- PS_CACHE$mid; half <- PS_CACHE$half; rho <- PS_CACHE$rho; notional <- PS_CACHE$notional

checks <- list()
record <- function(what, n, worst, tolerance, note = "") {
  checks[[length(checks) + 1L]] <<- data.frame(check = what, cases = n, worst = worst, tolerance = tolerance, passed = is.finite(worst) && worst <= tolerance, note = note)
}
draw <- function(n, a, b) sapply(seq_along(a), function(j) runif(n, a[j], b[j]))
npv <- function(x) p3_npv(x[1], x[2], rho, domestic_shift = x[3], foreign_shift = x[4])

# ---- the teacher: automatic differentiation against central differences of the value ------------------------------------------
x <- draw(30L, lo, hi)
steps <- c(1.5e-2, 1e-4, 1e-5, 1e-5)   # the width of each central difference: spot (yen), volatility, the two shifts
ad_err <- vapply(seq_len(nrow(x)), function(i) {
  v <- p3_value(x[i, 1], x[i, 2], rho, domestic_shift = x[i, 3], foreign_shift = x[i, 4])
  s <- v$sensitivity; cs <- v$curve_sensitivity
  ad <- c(s$d_npv[s$parameter == "spot"], s$d_npv[s$parameter == "fx_volatility"], sum(cs$npv_per_bp[cs$curve == "domestic"]) * 1e4, sum(cs$npv_per_bp[cs$curve == "foreign"]) * 1e4)
  fd <- vapply(1:4, \(j) { up <- x[i, ]; dn <- x[i, ]; up[j] <- up[j] + steps[j]; dn[j] <- dn[j] - steps[j]; (npv(up) - npv(dn)) / (2 * steps[j]) }, 0)
  max(abs(ad - fd) / abs(ad))
}, 0)
record("rmql's first derivatives (spot, FX volatility, domestic and foreign parallel DV01) by automatic differentiation against central differences of the value (largest relative difference)", 30L, max(ad_err), 1e-5)
gamma_err <- vapply(1:10, function(i) {
  v <- p3_value(x[i, 1], x[i, 2], rho, domestic_shift = x[i, 3], foreign_shift = x[i, 4], second_order = "full")
  ad <- p3_h(p3_pairs(v$second_order), "spot", "spot")
  h <- 0.15; up <- x[i, ]; dn <- x[i, ]; up[1] <- up[1] + h; dn[1] <- dn[1] - h
  fd <- (npv(up) - 2 * npv(x[i, ]) + npv(dn)) / h^2
  abs(ad - fd) / abs(ad)
}, 0)
record("rmql's gamma by second-order automatic differentiation against a three-point difference of the value (largest relative difference)", 10L, max(gamma_err), 1e-4)

# ---- the server's forward pass against a per-row forward from the saved weights ----------------------------------------------
w <- r$weights
w1 <- as.matrix(w$w1); w2 <- as.matrix(w$w2); w3 <- as.numeric(w$w3); b1 <- as.numeric(w$b1); b2 <- as.numeric(w$b2); b3 <- as.numeric(w$b3)
forward_row <- function(xr) {
  u <- (xr - mid) / half
  a1 <- vapply(seq_along(b1), \(j) tanh(sum(u * w1[, j]) + b1[j]), 0)
  a2 <- vapply(seq_along(b2), \(j) tanh(sum(a1 * w2[, j]) + b2[j]), 0)
  (sum(a2 * w3) + b3) * PS_CACHE$sd * notional + PS_CACHE$mean * notional   # yen
}
xs <- draw(200L, lo, hi)
own <- apply(xs, 1, forward_row)
api <- apply(xs, 1, \(xr) ps_net(xr)$value)
record("the server's forward pass against a per-row forward written here (largest relative difference)", 200L, max(abs(own - api) / abs(own)), 1e-12)

# ---- the backward pass against central differences of the forward pass --------------------------------------------------------
eps <- 1e-6
grad_err <- vapply(1:100, function(i) {
  g <- ps_net(xs[i, ])$gradient
  num <- vapply(1:4, function(j) { up <- xs[i, ]; dn <- xs[i, ]; h <- eps * half[j]; up[j] <- up[j] + h; dn[j] <- dn[j] - h; (forward_row(up) - forward_row(dn)) / (2 * h) }, 0)
  max(abs(g - num)) / max(abs(g))
}, 0)
record("the derivative with respect to the four inputs (backward pass) against central differences (largest difference / largest entry)", 100L, max(grad_err), 1e-6)

# ---- the network trained on the derivatives too: the same machinery, the other weights --------------------------------------
wd <- r$differential$weights
nd <- list(w1 = as.matrix(wd$w1), b1 = as.numeric(wd$b1), w2 = as.matrix(wd$w2), b2 = as.numeric(wd$b2), w3 = matrix(as.numeric(wd$w3), ncol = 1L), b3 = as.numeric(wd$b3))
forward_row_d <- function(xr) {
  u <- (xr - mid) / half
  a1 <- vapply(seq_along(nd$b1), \(j) tanh(sum(u * nd$w1[, j]) + nd$b1[j]), 0)
  a2 <- vapply(seq_along(nd$b2), \(j) tanh(sum(a1 * nd$w2[, j]) + nd$b2[j]), 0)
  (sum(a2 * nd$w3) + nd$b3) * PS_CACHE$sd * notional + PS_CACHE$mean * notional
}
own_d <- apply(xs[1:100, ], 1, forward_row_d); api_d <- apply(xs[1:100, ], 1, \(xr) ps_net(xr, PS_CACHE$net_d)$value)
record("the differential network: the server's forward pass against a per-row forward written here (largest relative difference)", 100L, max(abs(own_d - api_d) / abs(own_d)), 1e-12)
grad_err_d <- vapply(1:50, function(i) {
  g <- ps_net(xs[i, ], PS_CACHE$net_d)$gradient
  num <- vapply(1:4, function(j) { up <- xs[i, ]; dn <- xs[i, ]; h <- eps * half[j]; up[j] <- up[j] + h; dn[j] <- dn[j] - h; (forward_row_d(up) - forward_row_d(dn)) / (2 * h) }, 0)
  max(abs(g - num)) / max(abs(g))
}, 0)
record("the differential network: the derivative with respect to the four inputs (backward pass) against central differences (largest difference / largest entry)", 50L, max(grad_err_d), 1e-6)
record("the saved check of the derivative loss (the backward pass through the backward pass, against numerical gradients of the loss), from the training run", 6L, max(unlist(r$differential$gradient_check)), 1e-6)

# ---- the network's second derivatives against three-point differences of its value ------------------------------------------
sec_err <- vapply(1:50, function(i) {
  s2 <- ps_net_second(xs[i, ])
  three <- function(j) { h <- 1e-3 * half[j]; up <- xs[i, ]; dn <- xs[i, ]; up[j] <- up[j] + h; dn[j] <- dn[j] - h; (forward_row(up) - 2 * forward_row(xs[i, ]) + forward_row(dn)) / h^2 }
  c(abs(s2$spot - three(1)) / (abs(three(1)) + 1e-12 * notional), abs(s2$volga - three(2)) / (abs(three(2)) + 1e-12 * notional))
}, c(0, 0))
record("the network's gamma and volga (the difference of its own gradient) against three-point differences of its value (largest relative difference)", 50L, max(sec_err), 1e-3)

# ---- the API's table against the pieces above ----------------------------------------------------------------------------------
api_err <- vapply(1:20, function(i) {
  res <- prdc_surrogate_compute(list(spot = xs[i, 1], volatilityPct = 100 * xs[i, 2], domesticShiftBp = 1e4 * xs[i, 3], foreignShiftBp = 1e4 * xs[i, 4]))
  g <- ps_net(xs[i, ])$gradient
  d1 <- vapply(res$derivatives[1:4], \(d) d$network, 0)
  unit <- c(1, 0.01, 1e-4, 1e-4)
  max(abs(d1 - g * unit) / (abs(g * unit) + 1e-9), abs(res$network$value - ps_net(xs[i, ])$value) / res$network$value)
}, 0)
record("the API's network value and first derivatives (in the displayed units) against the functions above (largest relative difference)", 20L, max(api_err), 1e-12)

# ---- the differential network on fresh points: the vega error, against the recorded one --------------------------------------
dv <- apply(xf <- draw(300L, lo, hi), 1, \(xr) ps_net(xr, PS_CACHE$net_d)$gradient[2])
tv2 <- vapply(seq_len(nrow(xf)), \(i) { v <- p3_value(xf[i, 1], xf[i, 2], rho, domestic_shift = xf[i, 3], foreign_shift = xf[i, 4]); s <- v$sensitivity; s$d_npv[s$parameter == "fx_volatility"] }, 0)
vega_rel <- sqrt(mean((dv - tv2)^2)) / sqrt(mean(tv2^2))
rec_d <- r$differential$errors[r$differential$errors$set == "in_range", ]
record("fresh points inside the range: the relative RMSE of the differential network's vega is within a factor 1.5 of that recorded at training", 300L, max(vega_rel / rec_d$fx_vega_relative, rec_d$fx_vega_relative / vega_rel) - 1, 0.5,
       sprintf("vega relative RMSE %.2f%% (recorded %.2f%%)", 100 * vega_rel, 100 * rec_d$fx_vega_relative))

# ---- fresh points inside the range against the recorded error -----------------------------------------------------------------
xf <- draw(300L, lo, hi)
tv <- vapply(seq_len(nrow(xf)), \(i) npv(xf[i, ]), 0) / notional
nv <- apply(xf, 1, \(xr) ps_net(xr)$value) / notional
rmse <- sqrt(mean((nv - tv)^2))
rec <- r$errors[r$errors$set == "in_range", ]
ratio <- rmse / rec$value_rmse
record("fresh points inside the range: the RMSE of the value is within a factor 1.5 of that recorded at training", 300L, max(ratio, 1 / ratio) - 1, 0.5,
       sprintf("value RMSE %.2e (recorded %.2e)", rmse, rec$value_rmse))

summary <- do.call(rbind, checks)
utils::write.csv(summary, file.path(out_dir, "results", "summary.csv"), row.names = FALSE)
writeLines(c(
  "# Reconciliation of chapter 12.5 (a network that learned the three-factor PRDC value)",
  "",
  sprintf("Run %s with rmql %s. Synthetic inputs. `npm run reconcile:prdc-surrogate`.", format(Sys.time(), "%Y-%m-%d"), as.character(packageVersion("rmql"))),
  "",
  "The network is an approximation; its error against rmql is the *result* (in `server/data/cnn/prdc_surrogate_results.json` and on the page), not something to reconcile. What is checked here is the machinery that produces and compares the numbers: rmql's derivatives that serve as the reference, and the network's forward and backward passes.",
  "",
  "| Check | Cases | Largest difference | Tolerance | Result | Note |",
  "|---|---:|---:|---:|---|---|",
  sprintf("| %s | %d | %.3g | %.3g | %s | %s |", summary$check, summary$cases, summary$worst, summary$tolerance, ifelse(summary$passed, "pass", "FAIL"), summary$note)
), file.path(out_dir, "RECONCILIATION_PRDC_SURROGATE.md"), useBytes = TRUE)
print(summary[, c("cases", "worst", "tolerance", "passed")], row.names = FALSE)
if (!all(summary$passed)) stop("some checks of chapter 12.5 failed: ", paste(summary$check[!summary$passed], collapse = "; "))
cat("all", nrow(summary), "checks passed\n")
