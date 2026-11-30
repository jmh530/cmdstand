data {
  int<lower=0> trials;
}
parameters {
  real<lower=0, upper=1> theta;
}
generated quantities {
  real expected_successes = trials * theta;
  int successes = binomial_rng(trials, theta);
}
