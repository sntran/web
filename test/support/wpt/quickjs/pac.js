// The proxy auto-config (PAC) file of a test (`META: pac`), for
// `Web.Test.QuickJS.PAC`. The argument is a JSON object: `source` is the
// text of the PAC file, and `hosts` is a list of host names. The output is
// one line of JSON: the hosts for which the first entry of the result of
// `FindProxyForURL` is "DIRECT".
//
// The PAC files of WPT use only `dnsDomainIs` of the functions that a
// browser gives to a PAC file. A different function is not defined: the
// call throws, and the program stops with an error.

function dnsDomainIs(host, domain) {
  return host.length >= domain.length &&
    host.substring(host.length - domain.length) === domain;
}

const { source, hosts } = JSON.parse(scriptArgs[1]);
// An indirect eval runs the PAC file in the global scope, as a browser
// does.
const findProxyForURL = (0, eval)(source + "\n;FindProxyForURL");

const direct = hosts.filter((host) => {
  const result = String(findProxyForURL(`http://${host}/`, host));
  return result.split(";")[0].trim().toUpperCase() === "DIRECT";
});

console.log(JSON.stringify(direct));
