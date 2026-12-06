import cmdstan;
import std.exception : enforce;

void main(string[] args)
{
    auto fit = readSampleFit(args[1]);
    auto chain = fit.chain(0);
    enforce(fit.chainCount == 1 && chain.chainId == 7, "Unexpected chain");
    enforce(chain.variable("m").series(1, 2) == [23, 123], "Unexpected sampling trace");
    enforce(chain.warmupVariable("m").series(1, 2) == [-23], "Unexpected warmup trace");
}
