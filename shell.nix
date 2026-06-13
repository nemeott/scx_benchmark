{
  pkgs ? import <nixpkgs> { },
}:

pkgs.mkShell {
  packages = with pkgs; [
    sysbench # benchmarking tool
    bc # GNU calculator

    python313
    python313Packages.numpy
    python313Packages.matplotlib
    python313Packages.seaborn
  ];
}
