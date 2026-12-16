"""IPv4 route-set operations used by APM route lists.

Reads CIDRs from stdin (lines, spaces or commas). Subcommands:
  collapse            print normalized collapsed IPv4 prefixes
  exclude FILE        print stdin prefixes minus prefixes from FILE
  contains IP         exit 0 if IP belongs to any stdin prefix
"""
import ipaddress
import sys


def parse(text):
    networks = []
    for token in text.replace(',', ' ').split():
        networks.append(ipaddress.IPv4Network(token, strict=False))
    return networks


def collapse(networks):
    return sorted(ipaddress.collapse_addresses(networks))


def exclude(base, removed):
    remaining = list(collapse(base))
    for item in collapse(removed):
        next_remaining = []
        for network in remaining:
            if not network.overlaps(item):
                next_remaining.append(network)
            elif network.subnet_of(item):
                continue
            elif item.subnet_of(network):
                next_remaining.extend(network.address_exclude(item))
            else:
                next_remaining.append(network)
        remaining = next_remaining
    return collapse(remaining) if remaining else []


def main():
    if len(sys.argv) < 2:
        raise SystemExit('usage: route_sets.py collapse|exclude|contains')
    mode = sys.argv[1]
    try:
        if mode == 'collapse':
            networks = collapse(parse(sys.stdin.read()))
        elif mode == 'exclude':
            if len(sys.argv) != 3:
                raise SystemExit('usage: route_sets.py exclude FILE')
            with open(sys.argv[2], encoding='ascii') as stream:
                removed = parse(stream.read())
            networks = exclude(parse(sys.stdin.read()), removed)
        elif mode == 'contains':
            if len(sys.argv) != 3:
                raise SystemExit('usage: route_sets.py contains IP')
            address = ipaddress.IPv4Address(sys.argv[2])
            networks = parse(sys.stdin.read())
            raise SystemExit(0 if any(address in network for network in networks) else 1)
        else:
            raise SystemExit('unknown subcommand: ' + mode)
    except (OSError, ValueError) as error:
        print(f'route_sets.py: {error}', file=sys.stderr)
        raise SystemExit(1)
    for network in networks:
        print(network)


if __name__ == '__main__':
    main()
