// usage: node kyber.mjs <recipient> <amountWei>  -> prints "<calldata> <amountOutMinWei>"
const [rcpt, amt] = process.argv.slice(2);
const E='0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE', T='0xeDAcC73AE9f73235934f72a43388404E4a2C4A24';
const base='https://aggregator-api.kyberswap.com/base/api/v1';
const r=await (await fetch(`${base}/routes?tokenIn=${E}&tokenOut=${T}&amountIn=${amt}`)).json();
const b=await (await fetch(`${base}/route/build`,{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify({routeSummary:r.data.routeSummary,sender:rcpt,recipient:rcpt,slippageTolerance:100})})).json();
if(!b.data) { console.error(JSON.stringify(b)); process.exit(1); }
const minOut = BigInt(r.data.routeSummary.amountOut)*99n/100n;
console.log(b.data.data, minOut.toString(), b.data.routerAddress);
