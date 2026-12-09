module layout;

import std.algorithm : min, sort;
import std.conv : to;
import std.datetime.stopwatch : StopWatch;
import std.exception : enforce;
import std.math : sqrt;
import std.stdio : writefln, writeln;
import cmdstan.csv : readSampleCsv, decimalProbe;
import cmdstan.sampling : importExperiment, readSampleFit;

enum Order { separate, parameter, chain, draw }

size_t product(size_t a, size_t b)
{
    enforce(!a || b <= size_t.max / double.sizeof / a, "phase too large");
    return a * b;
}

// One borrowed affine view per chain. A slice roots the enclosing GC allocation.
struct Plane
{
    double[] data;
    const(double)[] packedOwner;
    size_t drawStep, columnStep;

    ref double at(size_t d, size_t p) return @safe
    {
        return data[d * drawStep + p * columnStep];
    }
}

Plane[] allocate(Order order, size_t chains, size_t draws, size_t columns)
{
    auto cells = product(draws, columns);
    auto total = product(chains, cells);
    auto planes = new Plane[chains];
    auto packed = order == Order.separate ? null : new double[total];
    foreach (c, ref plane; planes)
    {
        size_t first = c * cells;
        size_t span = cells;
        plane.packedOwner = packed;
        plane.drawStep = 1;
        plane.columnStep = draws;
        if (order == Order.parameter)
        {
            first = c * draws;
            plane.columnStep = chains * draws;
            span = cells ? (columns - 1) * plane.columnStep + draws : 0;
        }
        if (order == Order.draw)
        {
            plane.drawStep = columns;
            plane.columnStep = 1;
        }
        plane.data = order == Order.separate ? new double[cells] : packed[first .. first + span];
    }
    return planes;
}

struct Sink(bool selectOne = false)
{
    enum selected = selectOne;
    Order order;
    size_t chains, current, n, w;
    const(string)[] names;
    Plane[] warm, post;
    long allocNs, assemblyNs;

    void header(const(string)[] labels, size_t samples, size_t warmup)
    {
        if (post is null)
        {
            names = labels;
            n = samples;
            w = warmup;
            StopWatch timer;
            timer.start();
            auto width = selectOne ? 1 : names.length;
            post = allocate(order, chains, n, width);
            warm = allocate(order, chains, w, width);
            allocNs = timer.peek.total!"nsecs";
        }
        enforce(names == labels && samples == n && warmup == w, "incompatible header");
    }
}

double timed(string label, scope double delegate() op)
{
    StopWatch timer;
    timer.start();
    auto result = op();
    auto elapsed = timer.peek.total!"nsecs";
    writefln("%s,%d,%.17g", label, elapsed, result);
    return result;
}

double value(size_t c, size_t d, size_t p)
{
    return cast(double)((c * 71 + d * 239 + p * 97 + (p % 17) * (d % 31)) % 997) / 128;
}

// Finite, nonconstant synthetic draws with even iteration counts only.
double splitRhat(const(double)[] values, size_t half)
{
    auto parts = values.length / half;
    double within = 0, mean = 0, between = 0;
    foreach (i; 0 .. parts)
    {
        auto part = values[i*half .. (i+1)*half];
        auto center = consume(part) / half;
        foreach (x; part) within += (x-center)*(x-center);
        auto delta = center - mean;
        mean += delta / (i+1);
        between += delta*(center-mean);
    }
    within /= parts * (half-1);
    return sqrt((half-1.0)/half + between / ((parts-1)*within));
}

struct Ranked
{
    double x;
    size_t index;
}

// Half-integer ranks include all possible tie midpoints. Build once per shape.
double[] normalScores(size_t count)
{
    import core.stdc.math : erf;
    auto table = new double[2*count+1];
    foreach (k; 2 .. table.length)
    {
        auto prob = (k*0.5 - 0.375) / (count + 0.25);
        double lo = -9, hi = 9;
        foreach (_; 0 .. 50)
        {
            auto z = (lo+hi)/2;
            if (0.5*(1+erf(z/sqrt(2.0))) < prob) lo = z;
            else hi = z;
        }
        table[k] = (lo+hi)/2;
    }
    return table;
}

void normalize(Ranked[] pairs, const(double)[] scores, double[] outValues)
{
    pairs.sort!"a.x < b.x";
    size_t begin;
    while (begin < pairs.length)
    {
        auto end = begin+1;
        while (end < pairs.length && pairs[end].x == pairs[begin].x) ++end;
        foreach (pair; pairs[begin .. end])
            outValues[pair.index] = scores[begin+1+end];
        begin = end;
    }
}

void convergence(Plane[] planes, size_t n, bool checkScores = false)
{
    import std.algorithm : max;
    import std.math : fabs;
    auto size = planes.length*n;
    auto scores = normalScores(size);
    auto values = new double[size];
    auto pairs = new Ranked[size];
    timed("splitRhat", () {
        foreach (c, plane; planes)
            foreach (d; 0 .. n) values[c*n+d] = plane.at(d,0);
        return splitRhat(values,n/2);
    });
    double bulk, folded;
    timed("rankFoldRhat", () {
        foreach (i, ref pair; pairs) pair = Ranked(values[i],i);
        normalize(pairs,scores,values);
        bulk = splitRhat(values,n/2);
        auto median = (pairs[(size-1)/2].x + pairs[size/2].x)/2;
        foreach (ref pair; pairs) pair.x = fabs(pair.x-median);
        normalize(pairs,scores,values);
        folded = splitRhat(values,n/2);
        return max(bulk,folded);
    });
    if (checkScores)
    {
        writefln("bulkRef,0,%.17g", bulk);
        writefln("foldedRef,0,%.17g", folded);
    }
}

// Bounded-lag workload for ESS preprocessing. The result is a checksum of
// within-split autocovariances; it has no interpretation as an ESS estimate.
double lagChecksum(const(double)[] values, size_t half)
{
    double sum = 0;
    foreach (s; 0 .. values.length/half)
    {
        auto part = values[s*half .. (s+1)*half];
        auto center = consume(part)/half;
        foreach (lag; 0 .. min(half, 17))
            foreach (d; lag .. half)
                sum += (part[d]-center)*(part[d-lag]-center)/half;
    }
    return sum;
}

void essWork(Plane[] planes, size_t n, size_t columns)
{
    auto count = planes.length*n;
    auto scores = normalScores(count);
    auto pairs = new Ranked[count];
    auto workspace = new double[count];
    foreach (tail; [false,true])
        timed(tail ? "tailProxy" : "bulkProxy", () {
            double sum = 0;
            foreach (p; 0 .. min(columns,10))
            {
                foreach (c, plane; planes)
                    foreach (d; 0 .. n)
                        pairs[c*n+d] = Ranked(plane.at(d,p),c*n+d);
                if (tail)
                {
                    pairs.sort!"a.x < b.x";
                    foreach (frac; [0.05,0.95])
                    {
                        auto threshold = pairs[cast(size_t)((count-1)*frac)].x;
                        foreach (pair; pairs)
                            workspace[pair.index] = pair.x <= threshold;
                        sum += lagChecksum(workspace,n/2);
                    }
                }
                else
                {
                    normalize(pairs,scores,workspace);
                    sum += lagChecksum(workspace,n/2);
                }
            }
            return sum;
        });
}

void analyze(Plane[] planes, size_t n, size_t columns)
{
    auto scratch = new double[planes.length * n];
    foreach (width; [size_t(1), columns])
    {
        timed("moments" ~ width.to!string, () {
            double sum = 0;
            foreach (p; 0 .. width)
            {
                double mean = 0, m2 = 0;
                size_t count;
                foreach (plane; planes)
                    foreach (d; 0 .. n)
                    {
                        auto x = plane.at(d,p);
                        auto delta = x - mean;
                        mean += delta / ++count;
                        m2 += delta * (x - mean);
                    }
                auto variance = m2 / (count - 1);
                sum += mean + variance + sqrt(variance);
            }
            return sum;
        });
    }
    timed("lag1", () {
        double sum = 0;
        foreach (p; 0 .. columns)
            foreach (plane; planes)
            {
                double mean = 0, squares = 0, lag = 0;
                foreach (d; 0 .. n) mean += plane.at(d,p);
                mean /= n;
                double prev = 0;
                foreach (d; 0 .. n)
                {
                    auto x = plane.at(d,p) - mean;
                    squares += x*x;
                    lag += x*prev;
                    prev = x;
                }
                sum += lag / n + lag / squares;
            }
        return sum;
    });
    timed("gather", () {
        double sum = 0;
        foreach (p; 0 .. columns)
        {
            foreach (c, plane; planes)
                foreach (d; 0 .. n) scratch[c*n+d] = plane.at(d,p);
            // Read the materialized trace through an opaque boundary.
            sum += consume(scratch);
        }
        return sum;
    });
    timed("quantile", () {
        double sum = 0;
        foreach (p; 0 .. min(columns, 100))
        {
            foreach (c, plane; planes)
                foreach (d; 0 .. n) scratch[c*n+d] = plane.at(d,p);
            scratch.sort;
            sum += scratch[(scratch.length-1)/2];
        }
        return sum;
    });
    timed("rows", () {
        double sum = 0;
        foreach (plane; planes)
            foreach (d; 0 .. n)
                foreach (p; 0 .. columns / 4)
                {
                    auto a = plane.at(d,4*p);
                    auto b = plane.at(d,4*p+1);
                    auto c = plane.at(d,4*p+2);
                    auto e = plane.at(d,4*p+3);
                    sum += (a*e-b*c) + sqrt(1+(a+b)*(a+b));
                }
        return sum;
    });
}

pragma(inline, false)
double consume(const(double)[] trace)
{
    double sum = 0;
    foreach (x; trace) sum += x;
    return sum;
}

// Time construction plus one observed element. Vary the chain and coordinate.
void viewTimings(Order order, string[] paths)
{
    import cmdstan.posterior : variable;
    auto fit = readSampleFit(paths);
    auto selected = fit.variable("m");
    Sink!() sink;
    sink.order = order;
    sink.chains = paths.length;
    importExperiment(paths,sink);
    size_t[string] index;
    foreach (p,name; sink.names) index[name] = p;
    auto first = index["m.1.1"];
    enum repeats = 4096;
    timed("chainView", () {
        double sum = 0;
        foreach (i; 0 .. repeats) sum += fit.chain(i % paths.length).column("m.1.1")[i%2];
        return sum;
    });
    timed("structuredLookup", () {
        double sum = 0;
        foreach (i; 0 .. repeats)
            sum += fit.variable("m").byChain[i%paths.length].series(i%2,i%3)[i%2];
        return sum;
    });
    timed("namedAffine", () {
        double sum = 0;
        foreach (i; 0 .. repeats)
        {
            auto p = index[i%2 ? "m.1.1" : "m.2.3"];
            auto plane = sink.post[i%paths.length];
            sum += plane.at(i%2,p);
        }
        return sum;
    });
    timed("matrixAffine", () {
        double sum = 0;
        foreach (i; 0 .. repeats)
        {
            auto plane = sink.post[i%paths.length];
            auto row = i%2, col = i%3;
            sum += plane.at(i%2, first + row + 2*col);
        }
        return sum;
    });
    version (BenchMir)
    {
        import cmdstan.mir : asSlice;
        timed("mirSelect", () {
            double sum = 0;
            foreach (i; 0 .. repeats)
            {
                auto trace = selected.byChain[i%paths.length].asSlice[0 .. $, i%2,i%3];
                sum += trace[i%2];
            }
            return sum;
        });
    }
}

// Verify the physical phase independently of Plane.at, including chain ownership.
void verifyPhase(Order order, Plane[] planes, size_t draws, size_t columns,
                 size_t c, size_t p, const(double)[] expected)
{
    import core.memory : GC;
    auto plane = planes[c];
    enforce(expected.length == draws);
    if (!draws) return;
    if (order == Order.separate)
    {
        enforce(plane.data.length == draws * columns);
        if (p == 0)
            foreach (previous; planes[0 .. c])
                enforce(GC.addrOf(previous.data.ptr) != GC.addrOf(plane.data.ptr));
    }
    else
    {
        enforce(plane.packedOwner is planes[0].packedOwner);
        enforce(plane.packedOwner.length == planes.length * draws * columns);
    }
    foreach (d,x; expected)
    {
        double stored;
        final switch (order)
        {
            case Order.separate: stored = plane.data[p*draws+d]; break;
            case Order.parameter: stored = plane.packedOwner[(p*planes.length+c)*draws+d]; break;
            case Order.chain: stored = plane.packedOwner[(c*columns+p)*draws+d]; break;
            case Order.draw: stored = plane.packedOwner[(c*draws+d)*columns+p]; break;
        }
        enforce(x is stored && x is plane.at(d,p), "incorrect physical or logical coordinate");
    }
}

void verifySink(bool selected)(ref Sink!selected sink, string[] paths)
{
    foreach (c,path; paths)
    {
        auto chain = readSampleCsv(path);
        auto width = selected ? 1 : chain.columnNames.length;
        foreach (p,name; chain.columnNames[0 .. width])
        {
            verifyPhase(sink.order,sink.post,sink.n,width,c,p,chain.column(name));
            verifyPhase(sink.order,sink.warm,sink.w,width,c,p,chain.warmupColumn(name));
        }
    }
}

void main(string[] args)
{
    enforce(args.length >= 4, "ORDER csv|verify PATH... or ORDER memory C N P");
    auto order = args[1].to!Order;
    if (args[2] == "decimal")
    {
        import std.algorithm : splitter;
        import std.stdio : File;
        import std.string : strip;
        string[] fields;
        bool header;
        foreach (line; File(args[3]).byLine())
        {
            auto row = line.strip;
            if (!row.length || row[0] == '#') continue;
            if (header) foreach (field; row.splitter(',')) fields ~= field.idup;
            header = true;
        }
        timed("decimal", () => decimalProbe(fields, 1024));
        return;
    }
    if (args[2] == "views")
    {
        viewTimings(order,args[3 .. $]);
        return;
    }
    if (args[2] == "rankCheck")
    {
        auto planes = allocate(order,4,64,1);
        foreach (c,plane; planes)
            foreach (d; 0 .. 64)
                plane.at(d,0) = (1.0+c)*(cast(int)(d%7)-3);
        convergence(planes,64,true);
        return;
    }
    if (args[2] == "convert" || args[2] == "verifyConvert")
    {
        // Time the production chain reader plus allocation and phase copies.
        Sink!() sink;
        sink.chains = args.length-3;
        sink.order = order;
        long readNs;
        timed("readThenCopy", () {
            StopWatch readTimer;
            readTimer.start();
            auto fit = readSampleFit(args[3 .. $]);
            readNs = readTimer.peek.total!"nsecs";
            foreach (c; 0 .. sink.chains)
            {
                auto chain = fit.chain(c);
                sink.header(chain.columnNames,chain.sampleCount,chain.warmupCount);
                foreach (p,name; chain.columnNames)
                {
                    foreach (d,x; chain.column(name)) sink.post[c].at(d,p) = x;
                    foreach (d,x; chain.warmupColumn(name)) sink.warm[c].at(d,p) = x;
                }
            }
            return sink.n ? sink.post[0].at(0,0) : 0.0;
        });
        writefln("productionRead,%d,0", readNs);
        if (args[2] == "verifyConvert") verifySink(sink,args[3 .. $]);
        return;
    }
    if (args[2] == "select" || args[2] == "verifySelect")
    {
        Sink!true sink;
        sink.chains = args.length-3;
        sink.order = order;
        timed("selectedCsv", () {
            importExperiment(args[3 .. $], sink);
            return sink.n ? sink.post[0].at(0,0) : 0.0;
        });
        if (args[2] == "verifySelect") verifySink(sink,args[3 .. $]);
        return;
    }
    if (args[2] != "memory" && args[2] != "essWork")
    {
        enforce(args[2] == "csv" || args[2] == "verify");
        Sink!() sink;
        sink.order = order;
        sink.chains = args.length - 3;
        timed("csv", () {
            importExperiment(args[3 .. $], sink);
            return sink.n ? sink.post[0].at(0,0) : 0.0;
        });
        writefln("alloc,%d,0", sink.allocNs);
        writefln("assembly,%d,0", sink.assemblyNs);
        if (args[2] == "verify") verifySink(sink,args[3 .. $]);
        return;
    }
    enforce(args.length == 6);
    auto chains = args[3].to!size_t, n = args[4].to!size_t, columns = args[5].to!size_t;
    enforce(chains && n >= 4 && n % 2 == 0 && columns >= 4);
    auto planes = allocate(order, chains, n, columns);
    foreach (c, plane; planes)
        foreach (d; 0 .. n)
            foreach (p; 0 .. columns)
                plane.at(d,p) = value(c,d,p);
    if (args[2] == "essWork")
    {
        essWork(planes,n,columns);
        return;
    }
    convergence(planes, n);
    timed("pooledSum", () {
        double sum = 0;
        foreach (p; 0 .. columns)
        {
            if (order == Order.parameter)
            {
                auto start = p*chains*n;
                sum += consume(planes[0].packedOwner[start .. start+chains*n]);
            }
            else foreach (plane; planes)
            {
                if (plane.drawStep == 1)
                    sum += consume(plane.data[p*n .. (p+1)*n]);
                else foreach (d; 0 .. n) sum += plane.at(d,p);
            }
        }
        return sum;
    });
    timed("covariance", () {
        double mx = 0, my = 0, cross = 0;
        size_t count;
        foreach (plane; planes)
            foreach (d; 0 .. n)
            {
                auto x = plane.at(d,0), y = plane.at(d,1);
                auto delta = x-mx;
                ++count;
                mx += delta / count;
                my += (y-my)/count;
                cross += delta*(y-my);
            }
        return cross/(count-1);
    });
    analyze(planes, n, columns);
    if (order != Order.parameter)
    {
        Plane[] packed;
        timed("pack", () {
            packed = allocate(Order.parameter, chains, n, columns);
            foreach (p; 0 .. columns)
                foreach (c, plane; planes)
                    foreach (d; 0 .. n) packed[c].at(d,p) = plane.at(d,p);
            return packed[0].at(0,0);
        });
        foreach (p; 0 .. columns)
            foreach (c, plane; packed)
                foreach (d; 0 .. n)
                    enforce(plane.at(d,p) == value(c,d,p));
    }
}
