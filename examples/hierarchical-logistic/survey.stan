data {
  int<lower=1> J;
  array[J] int<lower=0> trials;
  array[J] int<lower=0> successes;
}
parameters {
  real mu;
  real<lower=0> sigma;
  vector[J] z;
}
transformed parameters {
  vector[J] log_odds = mu + sigma * z;
}
model {
  mu ~ normal(0, 1.5);
  sigma ~ normal(0, 1);
  z ~ std_normal();
  successes ~ binomial_logit(trials, log_odds);
}
generated quantities {
  vector[J] probability = inv_logit(log_odds);
}
