# Reconciliation of chapter 12.5 (a network that learned the three-factor PRDC value)

Run 2026-11-29 with rmql 0.5.0. Synthetic inputs. `npm run reconcile:prdc-surrogate`.

The network is an approximation; its error against rmql is the *result* (in `server/data/cnn/prdc_surrogate_results.json` and on the page), not something to reconcile. What is checked here is the machinery that produces and compares the numbers: rmql's derivatives that serve as the reference, and the network's forward and backward passes.

| Check | Cases | Largest difference | Tolerance | Result | Note |
|---|---:|---:|---:|---|---|
| rmql's first derivatives (spot, FX volatility, domestic and foreign parallel DV01) by automatic differentiation against central differences of the value (largest relative difference) | 30 | 7.4e-06 | 1e-05 | pass |  |
| rmql's gamma by second-order automatic differentiation against a three-point difference of the value (largest relative difference) | 10 | 4.91e-05 | 0.0001 | pass |  |
| the server's forward pass against a per-row forward written here (largest relative difference) | 200 | 1.59e-16 | 1e-12 | pass |  |
| the derivative with respect to the four inputs (backward pass) against central differences (largest difference / largest entry) | 100 | 3.18e-09 | 1e-06 | pass |  |
| the differential network: the server's forward pass against a per-row forward written here (largest relative difference) | 100 | 1.62e-16 | 1e-12 | pass |  |
| the differential network: the derivative with respect to the four inputs (backward pass) against central differences (largest difference / largest entry) | 50 | 2.15e-09 | 1e-06 | pass |  |
| the saved check of the derivative loss (the backward pass through the backward pass, against numerical gradients of the loss), from the training run | 6 | 6.15e-09 | 1e-06 | pass |  |
| the network's gamma and volga (the difference of its own gradient) against three-point differences of its value (largest relative difference) | 50 | 2.14e-05 | 0.001 | pass |  |
| the API's network value and first derivatives (in the displayed units) against the functions above (largest relative difference) | 20 | 5.4e-16 | 1e-12 | pass |  |
| fresh points inside the range: the relative RMSE of the differential network's vega is within a factor 1.5 of that recorded at training | 300 | 0.129 | 0.5 | pass | vega relative RMSE 1.54% (recorded 1.37%) |
| fresh points inside the range: the RMSE of the value is within a factor 1.5 of that recorded at training | 300 | 0.00417 | 0.5 | pass | value RMSE 2.79e-04 (recorded 2.80e-04) |
