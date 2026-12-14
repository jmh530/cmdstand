# Rscript benchmarks/layout/rhat_reference.R <empty output directory>
stopifnot(packageVersion("posterior") == "1.5.0")
args <- commandArgs(TRUE)
tail_ess <- "--tail" %in% args
mean_stat <- "--mean" %in% args || "--mcse" %in% args
mode <- if (length(args) > 1) substring(args[2], 3) else "n"
ess <- tail_ess || mean_stat || "--ess" %in% args
root <- args[1]
dir.create(root, recursive = TRUE, showWarnings = FALSE)
write_case <- function(label, columns) {
  dir <- file.path(root, label)
  dir.create(dir, showWarnings = FALSE)
  n <- nrow(columns[[1]])
  chains <- ncol(columns[[1]])
  for (c in seq_len(chains)) {
    path <- file.path(dir, paste0(c, ".csv"))
    writeLines(c("# model = trace_fixture", "# method = sample", paste("# id =", c),
                 paste("# num_samples =", n), "# num_warmup = 1",
                 "# thin = 1", "# save_warmup = 1",
                 paste(names(columns), collapse = ","),
                 paste(rep(999999, length(columns)), collapse = ","),
                 "# Adaptation terminated"), path)
    write.table(vapply(columns, function(x) x[, c], numeric(n)), path,
                append = TRUE, row.names = FALSE, col.names = FALSE, sep = ",")
  }
  if (ess) {
    targets <- setdiff(names(columns), "lp__")
    stat <- switch(mode, tail = posterior::ess_tail, ess = posterior::ess_bulk,
                   mean = posterior::ess_mean, mcse = posterior::mcse_mean)
    expected <- vapply(columns[targets], stat, numeric(1))
  } else {
    targets <- intersect(names(columns), c("theta", "scale", "shift", "constant", "binary", "oneflat"))
    expected <- vapply(columns[targets], posterior::rhat, numeric(1))
  }
  writeLines(paste(targets, ifelse(is.na(expected), "nan", sprintf("%.17g", expected))),
             file.path(dir, "expected.txt"))
}
if (ess) {
  if (mean_stat) {
    # The lag 2 and 3 correlations cancel at the truncation boundary.
    x <- matrix(c(1,0,0,1,0,1,0,0,0,0,-1,1,0,-1,0,-1,-1,1,1,0), ncol = 1)
    write_case(paste0(mode, 20), list(lp__ = x, original = x, shifted = x + 1))
  }
  set.seed(781)
  lengths <- c(5, 6, 9, 128, 129, 2048, 2051, 16384)
  if (tail_ess) lengths <- c(lengths, 3000)
  for (n in lengths) {
    iid <- matrix(round(rnorm(4*n), 8), n, 4)
    ar <- function(phi) apply(iid, 2, function(x)
      round(as.numeric(stats::filter(x, phi, method = "recursive")), 8))
    drift <- outer(seq_len(n), 1:4, function(d,c) d + c)
    columns <- list(lp__ = iid, iid = iid, sticky = ar(.995),
                    drift = drift, anti = ar(-.9), ties = round(iid),
                    constant = iid*0, oneflat = replace(iid, col(iid) == 1, 0))
    if (tail_ess) {
      if (n == 3000) {
        # Regression for accumulated FFT error with a constant first chain.
        set.seed(10)
        columns$oneflat <- matrix(sample.int(1000000, 4*n, replace = TRUE), n)
        columns$oneflat[, 1] <- 500000
      }
      columns$binary <- 1 * (iid > 0)
      columns$sparse <- 1 * (iid > 2.4)
      columns$middle <- replace(iid, row(iid) == ceiling(n/2), -1000)
    }
    if (mean_stat) {
      columns$middle <- replace(iid, row(iid) == ceiling(n/2), -1000)
      columns$offset <- 1e9 + round(iid * 128)
    }
    write_case(paste0(mode, n), columns)
  }
} else for (n in c(3, 8, 9, 2000)) {
  d <- 0:(n-1)
  base <- outer(d, 0:3, function(d,c) ((d*239 + c*71) %% 997) %% 17 - 8)
  if (n == 2000) base <- outer(d, 0:3, function(d,c) ((239*d + 1879*c) %% 8191) + d/8192)
  spread <- outer(d, 1:4, function(d,c) (d %% 4 - 1.5) * c^2)
  if (n == 9) spread[5, ] <- 1000
  columns <- list(lp__ = base, theta = base, scale = spread,
                  shift = sweep(base, 2, 10*(1:4), "+"), constant = base*0,
                  binary = outer(d, 1:4, function(d,c) (d+c) %% 2),
                  oneflat = replace(base, col(base) == 1, 0))
  if (n == 2000) for (i in 8:100) columns[[paste0("b", i)]] <- base + i
  write_case(paste0("n", n), columns)
}
