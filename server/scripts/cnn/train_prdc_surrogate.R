# A fully connected network that learned the present value of the three-factor PRDC (chapter 12.5). The teacher is rmql's closed-form
# valuation (compute_prdc_three_factor_value), which also returns the sensitivities by automatic differentiation in the same call. So the
# network's derivatives (the backward pass of 11.3, taken with respect to the input) can be set against exact ones, and the network's
# second derivatives against rmql's second-order automatic differentiation. Pure R: the forward and backward passes are the formulas of
# 11.2 and 11.3 for a dense layer, checked against numerical gradients before anything is trained. No deep-learning framework.
#
#   Rscript server/scripts/cnn/train_prdc_surrogate.R
#
# Writes server/data/cnn/prdc_surrogate_results.json (the weights, the learning curve, the errors inside and outside the range).
#
# Design:
#   input   x = (spot, FX volatility, domestic parallel shift, foreign parallel shift): the four variables of chapter 15's second
#           derivatives. The three correlations, the model and the note are those of the chapter 15 page (fixed). The inputs are
#           scaled to [-1, 1] by the training range.
#   output  the value of the note over its notional (1e8 yen), standardized by the mean and the standard deviation of the training set.
#   net     4 -> 32 -> 32 -> 1, tanh, full-batch Adam on the mean squared error of the value alone (the derivatives are not trained on).
#   differential  the same network from the same initial weights and the same data, trained on the value AND on the four derivatives
#           (differential machine learning, Huge-Savine 2020): the loss is the mean squared error of the value plus that of the
#           derivatives, each derivative scaled by its own size. The derivatives are rmql's automatic differentiation, which the teacher
#           returns for free. The gradient of the derivative part of the loss is the backward pass through the network's own backward pass.
#   teacher the value, the spot delta, the FX vega and the parallel DV01 of each curve (per unit of the shift), by automatic
#           differentiation, one valuation per point.

suppressPackageStartupMessages({
  library(rmql)
  library(jsonlite)
})
source(file.path("server", "R", "prdc_risk_model.R"))
source(file.path("server", "R", "prdc_three_factor_model.R"))

seed <- 20261129L
hidden <- 32L
epochs <- 6000L
n_train <- 4000L; n_val <- 1000L; n_test <- 1000L
rho <- unlist(P3_DEFAULTS$correlation, use.names = FALSE)   # (domestic-foreign, domestic-FX, foreign-FX)
notional <- PR_NOTE$notional
names_in <- c("spot", "fx_volatility", "domestic_shift", "foreign_shift")
# the training range: spot in yen, FX volatility, parallel shifts of the continuous zero rates
lo <- c(120, 0.06, -0.01, -0.01)
hi <- c(180, 0.20, 0.01, 0.01)
mid <- (lo + hi) / 2; half <- (hi - lo) / 2

# one valuation: the value over the notional and the four derivatives (per unit of each input), by automatic differentiation
teacher_one <- function(x) {
  v <- p3_value(x[1], x[2], rho, domestic_shift = x[3], foreign_shift = x[4])
  s <- v$sensitivity; cs <- v$curve_sensitivity
  list(value = v$summary$value / notional,
       grad = c(s$d_npv[s$parameter == "spot"], s$d_npv[s$parameter == "fx_volatility"],
                sum(cs$npv_per_bp[cs$curve == "domestic"]) * 1e4, sum(cs$npv_per_bp[cs$curve == "foreign"]) * 1e4) / notional)
}
teacher <- function(x) {
  r <- lapply(seq_len(nrow(x)), \(i) teacher_one(x[i, ]))
  list(value = vapply(r, \(a) a$value, 0), grad = t(vapply(r, \(a) a$grad, numeric(4))))
}
draw <- function(n, lo, hi) sapply(seq_along(lo), function(j) runif(n, lo[j], hi[j]))

# ---- the network (the same dense layers as train_bs_surrogate.R) ---------------------------------------------------
scale_in <- function(x) sweep(sweep(x, 2, mid, "-"), 2, half, "/")
init_params <- function(seed) {
  set.seed(seed)
  glorot <- function(a, b) matrix(rnorm(a * b, 0, sqrt(2 / (a + b))), a, b)
  list(w1 = glorot(4L, hidden), b1 = rep(0, hidden), w2 = glorot(hidden, hidden), b2 = rep(0, hidden), w3 = glorot(hidden, 1L), b3 = 0)
}
forward <- function(p, u) {
  a1 <- tanh(sweep(u %*% p$w1, 2, p$b1, "+"))
  a2 <- tanh(sweep(a1 %*% p$w2, 2, p$b2, "+"))
  list(a1 = a1, a2 = a2, y = as.vector(a2 %*% p$w3) + p$b3)
}
loss_of <- function(p, u, target) mean((forward(p, u)$y - target)^2)
backward <- function(p, u, target, with_input = FALSE) {
  fw <- forward(p, u); n <- nrow(u)
  dy <- 2 * (fw$y - target) / n
  dz2 <- (dy %*% t(p$w3)) * (1 - fw$a2^2)
  dz1 <- (dz2 %*% t(p$w2)) * (1 - fw$a1^2)
  g <- list(w1 = t(u) %*% dz1, b1 = colSums(dz1), w2 = t(fw$a1) %*% dz2, b2 = colSums(dz2), w3 = t(fw$a2) %*% matrix(dy), b3 = sum(dy))
  if (with_input) g$du <- dz1 %*% t(p$w1)
  g
}
output_gradient <- function(p, u) {   # d output / d scaled input, per row
  fw <- forward(p, u)
  dz2 <- matrix(p$w3, nrow(u), hidden, byrow = TRUE) * (1 - fw$a2^2)
  dz1 <- (dz2 %*% t(p$w2)) * (1 - fw$a1^2)
  dz1 %*% t(p$w1)
}

# ---- the numerical gradient check ---------------------------------------------------------------------------------
check_gradients <- function(eps = 1e-6) {
  set.seed(1)
  u <- matrix(runif(8 * 4, -1, 1), 8, 4); target <- rnorm(8)
  p <- init_params(7L); p$b1 <- rnorm(hidden, 0, 0.1); p$b2 <- rnorm(hidden, 0, 0.1); p$b3 <- 0.1
  g <- backward(p, u, target, with_input = TRUE)
  worst <- function(analytic, numeric) max(abs(as.vector(analytic) - numeric)) / max(abs(as.vector(analytic)))
  numeric_of <- function(name) {
    base <- p[[name]]
    vapply(seq_along(base), function(i) {
      up <- p; up[[name]][i] <- base[i] + eps
      dn <- p; dn[[name]][i] <- base[i] - eps
      (loss_of(up, u, target) - loss_of(dn, u, target)) / (2 * eps)
    }, 0)
  }
  num_u <- vapply(seq_along(u), function(i) { up <- u; up[i] <- u[i] + eps; dn <- u; dn[i] <- u[i] - eps; (loss_of(p, up, target) - loss_of(p, dn, target)) / (2 * eps) }, 0)
  c(w1 = worst(g$w1, numeric_of("w1")), b1 = worst(g$b1, numeric_of("b1")), w2 = worst(g$w2, numeric_of("w2")), b2 = worst(g$b2, numeric_of("b2")),
    w3 = worst(g$w3, numeric_of("w3")), b3 = worst(g$b3, numeric_of("b3")), input = worst(g$du, num_u))
}
check <- check_gradients()
cat("gradient check (largest difference / largest entry):", paste(names(check), signif(check, 3), collapse = ", "), "\n")
stopifnot(max(check) < 1e-6)

# ---- differential training: the loss on the network's own derivative with respect to the input ----------------------
# g = dy/du of the network, by the backward pass: s2 = (1 - a2^2) * w3, t1 = s2 W2', s1 = (1 - a1^2) * t1, g = s1 W1'. The loss on g is
# sum_j lam_j mean((g_j - G_j)^2); its gradient in the parameters is the backward pass through these four lines.
input_gradient <- function(p, u) {
  fw <- forward(p, u)
  s2 <- (1 - fw$a2^2) * matrix(as.vector(p$w3), nrow(u), hidden, byrow = TRUE)
  t1 <- s2 %*% t(p$w2)
  s1 <- (1 - fw$a1^2) * t1
  list(fw = fw, s2 = s2, t1 = t1, s1 = s1, g = s1 %*% t(p$w1))
}
loss_gradient <- function(p, u, G, lam) sum(lam * colMeans((input_gradient(p, u)$g - G)^2))
backward_gradient <- function(p, u, G, lam) {
  k <- input_gradient(p, u); n <- nrow(u); a1 <- k$fw$a1; a2 <- k$fw$a2
  e <- 2 * sweep(k$g - G, 2, lam, "*") / n                  # dL/dg
  dw1 <- t(e) %*% k$s1                                       # g = s1 W1'
  ds1 <- e %*% p$w1
  dt1 <- ds1 * (1 - a1^2)                                    # s1 = (1 - a1^2) * t1
  da1 <- ds1 * k$t1 * (-2 * a1)
  dw2 <- t(dt1) %*% k$s2                                     # t1 = s2 W2'
  ds2 <- dt1 %*% p$w2
  dw3 <- colSums(ds2 * (1 - a2^2))                           # s2 = (1 - a2^2) * w3
  da2 <- ds2 * matrix(as.vector(p$w3), n, hidden, byrow = TRUE) * (-2 * a2)
  dz2 <- da2 * (1 - a2^2)                                    # a2 = tanh(z2), z2 = a1 W2 + b2
  dw2 <- dw2 + t(a1) %*% dz2; db2 <- colSums(dz2)
  da1 <- da1 + dz2 %*% t(p$w2)
  dz1 <- da1 * (1 - a1^2)                                    # a1 = tanh(z1), z1 = u W1 + b1
  dw1 <- dw1 + t(u) %*% dz1; db1 <- colSums(dz1)
  list(w1 = dw1, b1 = db1, w2 = dw2, b2 = db2, w3 = matrix(dw3), b3 = 0)
}
check_gradient_loss <- function(eps = 1e-6) {
  set.seed(2)
  u <- matrix(runif(8 * 4, -1, 1), 8, 4); G <- matrix(rnorm(8 * 4), 8, 4); lam <- c(0.3, 1, 2, 0.5)
  p <- init_params(9L); p$b1 <- rnorm(hidden, 0, 0.1); p$b2 <- rnorm(hidden, 0, 0.1); p$b3 <- 0.1
  g <- backward_gradient(p, u, G, lam)
  vapply(names(p), function(name) {
    base <- p[[name]]
    num <- vapply(seq_along(base), function(i) {
      up <- p; up[[name]][i] <- base[i] + eps
      dn <- p; dn[[name]][i] <- base[i] - eps
      (loss_gradient(up, u, G, lam) - loss_gradient(dn, u, G, lam)) / (2 * eps)
    }, 0)
    max(abs(as.vector(g[[name]]) - num)) / max(abs(as.vector(g[[name]])), 1e-12)
  }, 0)
}
check_diff <- check_gradient_loss()
cat("gradient check of the derivative loss (largest difference / largest entry):", paste(names(check_diff), signif(check_diff, 3), collapse = ", "), "\n")
stopifnot(max(check_diff[names(check_diff) != "b3"]) < 1e-6)

# ---- data and training --------------------------------------------------------------------------------------------
set.seed(seed)
t_data <- Sys.time()
x_train <- draw(n_train, lo, hi); x_val <- draw(n_val, lo, hi); x_test <- draw(n_test, lo, hi)
tr_train <- teacher(x_train); tr_val <- teacher(x_val); tr_test <- teacher(x_test)
teacher_seconds <- as.numeric(difftime(Sys.time(), t_data, units = "secs"))
cat(sprintf("teacher data: %d valuations with their derivatives in %.0f s\n", n_train + n_val + n_test, teacher_seconds))
y_mean <- mean(tr_train$value); y_sd <- sd(tr_train$value)
y_train <- (tr_train$value - y_mean) / y_sd; y_val <- (tr_val$value - y_mean) / y_sd
u_train <- scale_in(x_train); u_val <- scale_in(x_val)
# the derivative targets in the network's own units: d(standardized value) / d(scaled input), and the weight of each derivative (its own size)
G_train <- sweep(tr_train$grad, 2, half, "*") / y_sd; G_val <- sweep(tr_val$grad, 2, half, "*") / y_sd
lam <- 0.25 / colMeans(G_train^2)

# the network's value over the notional and its derivatives with respect to the four inputs, per unit of each input
predict <- function(p, x) {
  u <- scale_in(x)
  list(value = forward(p, u)$y * y_sd + y_mean,
       grad = output_gradient(p, u) * y_sd / rep(half, each = nrow(x)))
}

p <- init_params(seed)
m <- lapply(p, \(a) a * 0); v <- m
lr0 <- 5e-3; beta1 <- 0.9; beta2 <- 0.999
curve <- list()
t0 <- Sys.time()
for (epoch in seq_len(epochs)) {
  g <- backward(p, u_train, y_train)
  lr <- lr0 * (0.02 + 0.98 * 0.5 * (1 + cos(pi * epoch / epochs)))
  for (nm in names(p)) {
    m[[nm]] <- beta1 * m[[nm]] + (1 - beta1) * g[[nm]]
    v[[nm]] <- beta2 * v[[nm]] + (1 - beta2) * g[[nm]]^2
    p[[nm]] <- p[[nm]] - lr * (m[[nm]] / (1 - beta1^epoch)) / (sqrt(v[[nm]] / (1 - beta2^epoch)) + 1e-8)
  }
  if (epoch %% 50 == 0 || epoch == 1) curve[[length(curve) + 1L]] <- list(epoch = epoch, train_mse = loss_of(p, u_train, y_train), validation_mse = loss_of(p, u_val, y_val))
  if (epoch %% 1000 == 0) cat(sprintf("epoch %d: train %.3e, validation %.3e\n", epoch, curve[[length(curve)]]$train_mse, curve[[length(curve)]]$validation_mse))
}
elapsed <- as.numeric(difftime(Sys.time(), t0, units = "secs"))

# ---- the same network trained on the value and on the derivatives (differential machine learning) ------------------------
pd <- init_params(seed)                                  # the same initial weights
md <- lapply(pd, \(a) a * 0); vd <- md
curve_d <- list()
t0 <- Sys.time()
for (epoch in seq_len(epochs)) {
  g1 <- backward(pd, u_train, y_train); g2 <- backward_gradient(pd, u_train, G_train, lam)
  lr <- lr0 * (0.02 + 0.98 * 0.5 * (1 + cos(pi * epoch / epochs)))
  for (nm in names(pd)) {
    gg <- g1[[nm]] + g2[[nm]]
    md[[nm]] <- beta1 * md[[nm]] + (1 - beta1) * gg
    vd[[nm]] <- beta2 * vd[[nm]] + (1 - beta2) * gg^2
    pd[[nm]] <- pd[[nm]] - lr * (md[[nm]] / (1 - beta1^epoch)) / (sqrt(vd[[nm]] / (1 - beta2^epoch)) + 1e-8)
  }
  if (epoch %% 50 == 0 || epoch == 1) curve_d[[length(curve_d) + 1L]] <- list(epoch = epoch, train_mse = loss_of(pd, u_train, y_train), validation_mse = loss_of(pd, u_val, y_val),
                                                                         train_derivative = loss_gradient(pd, u_train, G_train, lam), validation_derivative = loss_gradient(pd, u_val, G_val, lam))
  if (epoch %% 1000 == 0) cat(sprintf("differential, epoch %d: value %.3e, derivative %.3e (validation %.3e, %.3e)\n", epoch, curve_d[[length(curve_d)]]$train_mse,
                                       curve_d[[length(curve_d)]]$train_derivative, curve_d[[length(curve_d)]]$validation_mse, curve_d[[length(curve_d)]]$validation_derivative))
}
elapsed_d <- as.numeric(difftime(Sys.time(), t0, units = "secs"))

# ---- errors: in the range, and out of it one input at a time ------------------------------------------------------
# The errors of the derivatives are in the units of the notional (yen per notional per unit of the input), and the relative error is
# the root mean square error over the root mean square of the exact derivative.
grad_names <- c("spot_delta", "fx_vega", "domestic_dv01", "foreign_dv01")
errors <- function(x, tr, net) {
  pr <- predict(net, x)
  e <- list(n = nrow(x), value_rmse = sqrt(mean((pr$value - tr$value)^2)), value_max_abs = max(abs(pr$value - tr$value)), value_mean = mean(tr$value))
  for (j in 1:4) {
    e[[paste0(grad_names[j], "_rmse")]] <- sqrt(mean((pr$grad[, j] - tr$grad[, j])^2))
    e[[paste0(grad_names[j], "_relative")]] <- sqrt(mean((pr$grad[, j] - tr$grad[, j])^2)) / sqrt(mean(tr$grad[, j]^2))
  }
  e
}
set.seed(seed + 1L)
outside <- function(j, a, b, n = 300L) { x <- draw(n, lo, hi); x[, j] <- runif(n, a, b); x }
sets <- list(
  in_range = x_test,
  spot_high = outside(1, 190, 220), spot_low = outside(1, 90, 110),
  volatility_high = outside(2, 0.25, 0.35),
  domestic_shift_high = outside(3, 0.02, 0.04), foreign_shift_high = outside(4, 0.02, 0.04)
)
labels <- c(in_range = "学習範囲の中", spot_high = "スポットが高い（190〜220 円）", spot_low = "スポットが低い（90〜110 円）", volatility_high = "FX ボラティリティが高い（25〜35%）",
            domestic_shift_high = "円金利が上がる（+2〜+4%）", foreign_shift_high = "外貨金利が上がる（+2〜+4%）")
truth <- lapply(names(sets), function(k) if (k == "in_range") tr_test else teacher(sets[[k]]))
table_of <- function(net) lapply(seq_along(sets), function(i) c(list(set = names(sets)[i], label = unname(labels[names(sets)[i]])), errors(sets[[i]], truth[[i]], net)))
error_table <- table_of(p); error_table_d <- table_of(pd)
show <- function(tab, name) for (e in tab) cat(sprintf("%-13s %-20s value RMSE %.2e, delta %.1f%%, vega %.1f%%, domestic DV01 %.1f%%, foreign DV01 %.1f%%\n", name, e$set, e$value_rmse,
                                    100 * e$spot_delta_relative, 100 * e$fx_vega_relative, 100 * e$domestic_dv01_relative, 100 * e$foreign_dv01_relative))
show(error_table, "value only"); show(error_table_d, "differential")

# ---- the curve along the spot, the others at the base point (150, 12%, 0, 0): the value and the delta -----------------
base <- c(150, 0.12, 0, 0)
grid <- seq(90, 220, length.out = 53)
xg <- matrix(rep(base, each = length(grid)), length(grid)); xg[, 1] <- grid
tg <- teacher(xg); pg <- predict(p, xg); pgd <- predict(pd, xg)
curves <- list(spot = list(grid = grid, exact_value = tg$value, network_value = pg$value, exact_delta = tg$grad[, 1], network_delta = pg$grad[, 1],
                           differential_value = pgd$value, differential_delta = pgd$grad[, 1]))

out <- list(
  meta = list(script = "server/scripts/cnn/train_prdc_surrogate.R", rmql_version = as.character(packageVersion("rmql")), generated = format(Sys.time(), "%Y-%m-%d %H:%M:%S"), seed = seed,
              r_version = paste(R.version$major, R.version$minor, sep = "."), platform = R.version$platform, training_seconds = elapsed, teacher_seconds = teacher_seconds),
  settings = list(inputs = names_in, range_low = lo, range_high = hi, hidden = hidden, activation = "tanh", epochs = epochs, optimizer = "Adam, full batch, cosine decay", learning_rate = lr0,
                  n_train = n_train, n_validation = n_val, n_test = n_test, notional = notional, output_mean = y_mean, output_sd = y_sd,
                  correlation = as.list(setNames(rho, c("domesticForeign", "domesticFx", "foreignFx"))), base_point = setNames(as.list(base), names_in)),
  gradient_check = as.list(check),
  weights = lapply(p, \(a) if (is.matrix(a)) lapply(seq_len(nrow(a)), \(i) a[i, ]) else as.list(a)),
  learning_curve = curve, errors = error_table, curves = curves,
  differential = list(
    description = "the same network, the same initial weights and data, trained on the value and on the four derivatives (differential machine learning)",
    training_seconds = elapsed_d, derivative_weights = as.list(setNames(lam, names_in)), gradient_check = as.list(check_diff),
    weights = lapply(pd, \(a) if (is.matrix(a)) lapply(seq_len(nrow(a)), \(i) a[i, ]) else as.list(a)),
    learning_curve = curve_d, errors = error_table_d)
)
dir.create(file.path("server", "data", "cnn"), recursive = TRUE, showWarnings = FALSE)
path <- file.path("server", "data", "cnn", "prdc_surrogate_results.json")
write_json(out, path, auto_unbox = TRUE, digits = NA, pretty = FALSE, na = "null")
cat(sprintf("written: %s (%.0f KB); training took %.0f s (value only) and %.0f s (differential)\n", normalizePath(path, winslash = "/"), file.size(path) / 1024, elapsed, elapsed_d))
