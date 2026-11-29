module cmdstan.install_main;

import cmdstan.installer : runInstaller;

int main(string[] args)
{
    return runInstaller(args);
}
