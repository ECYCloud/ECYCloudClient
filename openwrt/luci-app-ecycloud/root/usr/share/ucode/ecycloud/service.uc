'use strict';

import { access, lsdir, lstat, mkdir, open, readfile, readlink, rename, rmdir, symlink, unlink, writefile } from 'fs';
import { cursor } from 'uci';

import * as clash from 'ecycloud.clash';
import * as network from 'ecycloud.network';
import * as panel from 'ecycloud.panel';
import * as icons from 'ecycloud.icons';
import * as profile from 'ecycloud.profile';
import * as statistics from 'ecycloud.statistics';
import * as release from 'ecycloud.release';

import { API_FILE, CONF_DIR, DELAY_FILE, KICK_FILE, PROFILE_FILE, RENEW_FILE, RUNTIME_VIEW, RUN_ROOT, SPEED_FILE, STATE_DIR,
		 commitConfig, coreRunning, creds, ensurePrivateDir, freeKiB, instances, log, panelDirectHosts, randomHex, sessionBinding, sessionKey, sessionValid, touchAccountDir,
		 markKicked, mihomoBin, readJson, setError, setState, settings, sha256File, shellquote, state, timestamp,
		 writeFlashJson, writeJson, writePrivateJson } from 'ecycloud.common';

const SELECTOR_FILE = `${CONF_DIR}/selectors.json`;
const SPEED_QUOTA_FILE = `${CONF_DIR}/speed_quota.json`;
const DELAY_LOCK = `${STATE_DIR}/delay.lock`;
const SPEED_LOCK = `${STATE_DIR}/speed.lock`;
const UPDATE_FILE = `${STATE_DIR}/update.json`;
const UPDATE_LOCK = `${STATE_DIR}/update.lock`;
const UPDATE_KEEP = 8;
const UPDATE_INTERRUPTED = '后台更新已中断，请重试';
const INIT = '/etc/init.d/ecycloud';

/* 与面板 /user/speed-test 同一口径：同账号同节点 1 小时 5 次成功，面板标记 speed_test_unlimited 的账号（超级管理员）不限 */
const SPEED_LIMIT = 5;
const SPEED_WINDOW = 3600;
/* 内核自己按 10 并发分批测整组，客户端取 8：再高就互相抢带宽把延迟测虚高 */
const DELAY_CONCURRENCY = 8;

/* procd 先跑 stop_service 再杀实例，看门狗因此可能在撤规则之后又把规则铺回去 */
const STOP_FILE = `${STATE_DIR}/stopping`;
const BLOCK_FILE = `${STATE_DIR}/blocked.json`;

function stopping() {
	return access(STOP_FILE);
};

/* 等面板续期的状态另存闪存：重启后 tmpfs 里的 blocked.json 没了，仍要按续期退避重试、续费后自动恢复 */
function blockedState() {
	const blocked = readJson(BLOCK_FILE);
	if (blocked != null)
		return blocked;
	const saved = readJson(RENEW_FILE);
	return length(saved?.reason) && saved.session == creds().session_id ? { reason: saved.reason, renew: true } : null;
};

function clearRenewal() {
	if (access(RENEW_FILE))
		unlink(RENEW_FILE);
};

/* 测延迟、测速的后台进程发现节点目录换版时排一次配置刷新；ucode 不提升函数，enqueueUpdate 定义在后面 */
let refreshLater;

export function selectors() {
	const saved = readJson(SELECTOR_FILE);
	if (type(saved) != 'object' || type(saved.selected) != 'object')
		return {};

	const account = lc(trim(creds().email ?? ''));
	return length(account) && saved.account == account ? saved.selected : {};
};

/* 与客户端 _recentNodeLimit 同值 */
const RECENT_LIMIT = 200;

function recentNodes() {
	const saved = readJson(SELECTOR_FILE);
	return type(saved?.recent) == 'array' && saved.account == lc(trim(creds().email ?? '')) ? saved.recent : [];
};

function saveRecent(names) {
	writePrivateJson(SELECTOR_FILE, { account: lc(trim(creds().email ?? '')), selected: selectors(), recent: names });
};

function pinnedNodes() {
	return [ ...recentNodes(), ...values(selectors()) ];
};

/* 面板单次最多按名给 500 个；每批的应答要整份解析进内存，取小一些 */
const NAMES_CHUNK = 200;

/* 按名向面板取节点；应答的 stamp 与手里的目录对不上（面板的节点或模板已变）时 stale 为真 */
function fetchNodes(names, stamp) {
	const nodes = [];
	for (let at = 0; at < length(names); at += NAMES_CHUNK) {
		const res = panel.nodes({ names: slice(names, at, at + NAMES_CHUNK) });
		if (!res.ok)
			return res;
		if (res.data?.stamp != stamp)
			return { ok: false, stale: true, msg: '面板节点已变化，请重试' };
		for (let node in (type(res.data.nodes) == 'array' ? res.data.nodes : []))
			push(nodes, node);
	}
	return { ok: true, nodes };
};

function unknownNodes(names, known) {
	return uniq(filter(names, name => known[name] == null && match(name, /^node-[0-9]+$/)));
};

/* 节点很多时缓存、内核与节点页都只有在用的节点。面板给了节点目录（catalog）就向面板按需取其余节点；
   没给（旧面板）而节点又超过本机上限时，整份节点目录另存，用到时再从里面装入 */
function fetchProfile(locale) {
	let fetched;
	let paged;
	for (let attempt = 0; ; attempt++) {
		fetched = panel.clashProfile(locale);
		if (!fetched.ok)
			return fetched;
		paged = profile.catalogOf(fetched.data);
		if (paged === false)
			return { ok: false, status: 200, msg: '面板配置不规范：\n面板下发的不是一份完整配置' };
		if (paged == null)
			break;
		/* 用户选过的节点不在面板下发的这部分里：按名取回并入，离线启动时它们还在 */
		const missing = unknownNodes(pinnedNodes(), paged.ranks);
		const extra = length(missing) ? fetchNodes(missing, paged.stamp) : { ok: true, nodes: [] };
		if (extra.ok) {
			profile.mergeNodes(fetched.data, extra.nodes);
			break;
		}
		if (!extra.stale || attempt > 0)
			return extra;
	}
	const loaded = profile.workingSet(fetched.data.config, pinnedNodes());
	const res = panel.withNodePayloads(fetched, loaded);
	if (!res.ok)
		return res;
	if (paged != null && loaded != null)
		res.data.catalog = profile.trimCatalog(fetched.data, loaded);
	return profile.storeCatalog(fetched.data, paged != null ? null : loaded) ? res : { ok: false, msg: '无法保存节点目录' };
};

function build(remote, cfg, api) {
	panelDirectHosts(true);
	const assembled = profile.assemble(remote, cfg, api, selectors());
	if (!assembled.ok)
		return assembled;

	const json = sprintf('%J', assembled.config);
	if (readfile(`${cfg.runDir}/config.json`) == json && !profile.geodataMissing(cfg.runDir)) {
		const kernel = profile.writeKernel(cfg.runDir, assembled.config);
		return kernel.ok ? { ...profile.writeNodeProviders(cfg.runDir, assembled.config), json } : kernel;
	}

	const written = profile.write(cfg.runDir, assembled.config);
	if (!written.ok)
		return written;

	const valid = profile.validate(cfg.runDir);
	const providers = valid.ok ? profile.writeNodeProviders(cfg.runDir, assembled.config) : valid;
	if (!providers.ok) {
		const restored = profile.rollback(cfg.runDir);
		return { ok: false, transient: valid.transient == true,
			error: `${valid.ok ? providers.error : (valid.transient ? '配置校验未能完成：' : '配置未通过内核校验：') + valid.error}${restored ? '' : '；恢复旧配置失败'}` };
	}

	return { ok: true, json };
};

function saveSelectors(next) {
	if (type(next) != 'object')
		return;

	const snap = selectors();
	let dirty = false;

	for (let group, name in next) {
		if (!length(group) || !length(name) || snap[group] == name)
			continue;
		snap[group] = name;
		dirty = true;
	}

	if (dirty)
		writePrivateJson(SELECTOR_FILE, { account: lc(trim(creds().email ?? '')), selected: snap, recent: recentNodes() });
};

export function rememberSelector(group, name) {
	if (!length(group) || !length(name))
		return;

	const next = {};
	next[group] = name;
	saveSelectors(next);
};

/* 分页模式下把缓存里没有的节点按名向面板取回并入，再按「只更新节点」的做法让内核重载。一次最多取 RECENT_LIMIT 个 */
function loadRemoteNodes(names, cached, pending) {
	const have = {};
	for (let node in profile.nodesOf(cached.config))
		have[node.name] = true;
	const missing = slice(unknownNodes(names, have), 0, RECENT_LIMIT);
	if (!length(missing))
		return { ok: true };
	const before = recentNodes();
	const pin = wanted => saveRecent(slice([ ...wanted, ...filter(before, name => !(name in wanted)) ], 0, RECENT_LIMIT));
	const fetched = fetchNodes(missing, cached.catalog.stamp);
	if (!fetched.ok) {
		/* 目录换版：记进最近装入名单，随后的配置刷新会把它们一起取回 */
		if (fetched.stale)
			pin(missing);
		return { ok: false, stale: fetched.stale == true, error: fetched.msg };
	}
	profile.mergeNodes(cached, fetched.nodes);
	const found = filter(missing, name => cached.catalog.ranks[name] != null);
	if (!length(found))
		return { ok: true };

	pin(found);
	const cfg = settings();
	const checked = profile.inspect(cached.config);
	const loaded = checked.ok ? profile.workingSet(cached.config, pinnedNodes()) : null;
	const res = loaded == null ? { ok: checked.ok, msg: checked.error, data: cached } : panel.withNodePayloads({ ok: true, data: cached }, loaded);
	if (res.ok && loaded != null)
		res.data.catalog = profile.trimCatalog(cached, loaded);
	const built = res.ok ? build(res.data.config, cfg, clash.endpoint() ?? clash.reserve()) : { ok: false, error: res.msg };
	const updated = built.ok && clash.ready() ? clash.updateProxyProviders(json(built.json)) : built;
	if (updated.ok && profile.store(res.data, pending))
		return { ok: true };
	if (built.ok)
		profile.rollback(cfg.runDir);
	saveRecent(before);
	return { ok: false, error: updated.error ?? '无法保存已装入的节点' };
};

/* 把缓存里没有的节点装进来：沿用「只更新节点」的做法，重写节点文件后让内核按文件重载，不重启内核。
   只能由后台进程调用：要联网或读整份节点目录 */
export function loadNodes(names) {
	const pending = access(profile.PENDING_FILE);
	const cached = profile.cached(pending);
	if (type(cached?.catalog) == 'object')
		return loadRemoteNodes(names, cached, pending);
	if (!access(profile.CATALOG_INDEX))
		return { ok: true };
	const have = {};
	for (let node in profile.nodesOf(cached?.config))
		have[node.name] = true;
	if (!length(filter(names, name => !have[name])))
		return { ok: true };
	const index = profile.catalog(cached, true);
	const missing = filter(names, name => !have[name] && name in (index?.members?.[profile.NODE_PROVIDER] ?? []));
	const full = length(missing) ? profile.catalog(cached) : null;
	if (full == null)
		return { ok: true };

	const before = recentNodes();
	saveRecent(slice([ ...missing, ...filter(before, name => !(name in missing)) ], 0, RECENT_LIMIT));
	const cfg = settings();
	const res = panel.withNodePayloads({ ok: true, data: { ...cached, config: full.config, node_labels: index.labels } },
		profile.workingSet(full.config, pinnedNodes()));
	const built = res.ok ? build(res.data.config, cfg, clash.endpoint() ?? clash.reserve()) : { ok: false, error: res.msg };
	const updated = built.ok && clash.ready() ? clash.updateProxyProviders(json(built.json)) : built;
	if (updated.ok && profile.store(res.data, pending))
		return { ok: true };
	if (built.ok)
		profile.rollback(cfg.runDir);
	saveRecent(before);
	return { ok: false, error: updated.error ?? '无法保存已装入的节点' };
};

export function applySelectors() {
	const snap = selectors();
	const current = clash.proxies();
	if (!current.ok)
		return;

	for (let group, name in snap) {
		const entry = current.data?.proxies?.[group];
		if (entry?.type != 'Selector' || !(name in (entry.all ?? [])) || entry.now == name)
			continue;
		const res = clash.select(group, name);
		if (res.ok && length(entry.now))
			clash.closeVia(entry.now);
	}
};

function speedUnlimited() {
	return panel.account()?.speed_test_unlimited == true;
};

function speedStamps() {
	const saved = readJson(SPEED_QUOTA_FILE);
	const account = lc(trim(creds().email ?? ''));
	return length(account) && saved?.account == account && type(saved.nodes) == 'object'
		? saved.nodes : {};
};

function saveSpeedStamps(nodes) {
	const kept = {};

	for (let name, stamps in nodes)
		if (length(stamps))
			kept[name] = stamps;

	writePrivateJson(SPEED_QUOTA_FILE, { account: lc(trim(creds().email ?? '')), nodes: kept });
};

function freshStamps(list, now) {
	const out = [];

	for (let stamp in (type(list) == 'array' ? list : []))
		if (+stamp >= now - SPEED_WINDOW)
			push(out, +stamp);

	return out;
};

/* 本地先按同一口径拦一次：面板仍是权威，但已知超限的节点不必再跑一趟 /user/speed-test */
export function speedQuota(names) {
	if (speedUnlimited())
		return { allowed: names, msg: '' };

	const now = time();
	const nodes = speedStamps();
	const allowed = [];
	let reset = 0;

	for (let name in names) {
		const stamps = freshStamps(nodes[name], now);
		if (length(stamps) < SPEED_LIMIT) {
			push(allowed, name);
			continue;
		}
		const at = stamps[0] + SPEED_WINDOW;
		if (!reset || at < reset)
			reset = at;
	}

	return {
		allowed,
		msg: length(allowed)
			? ''
			: `测速次数已达上限，请在 ${int((reset - now + 59) / 60)} 分钟后再试`
	};
};

export function noteSpeedSuccess(name) {
	if (speedUnlimited() || !length(name))
		return;

	const now = time();
	const nodes = speedStamps();
	nodes[name] = freshStamps(nodes[name], now);
	push(nodes[name], now);
	saveSpeedStamps(nodes);
};

export function noteSpeedDenied(name, resetAt) {
	if (speedUnlimited() || !length(name))
		return;

	const oldest = (+resetAt > 0 ? +resetAt : time() + SPEED_WINDOW) - SPEED_WINDOW;
	const nodes = speedStamps();
	const stamps = [];

	for (let i = 0; i < SPEED_LIMIT; i++)
		push(stamps, oldest);

	nodes[name] = stamps;
	saveSpeedStamps(nodes);
};

export function syncIcons() {
	icons.sync();
};

export function runCloseVia(outbound) {
	clash.closeVia(outbound);
};

export function closeViaLater(outbound) {
	if (!length(outbound))
		return;

	system(`${shellquote('/usr/libexec/ecycloud-ctl')} close-via ${shellquote(outbound)} >/dev/null 2>&1 &`);
};

function keepTrafficRank() {
	try {
		statistics.clear(true);
	} catch (e) {
		log('warning', `traffic rank not saved: ${e.message}`);
	}
};

/* 账号目录 30 天未用才回收，当前账号的目录永不回收 */
const ACCOUNT_RETENTION = 30 * 86400;

function recentlyUsed(dir) {
	const used = +(readfile(`${dir}/.last-used`) ?? 0);
	return lstat(dir)?.type == 'directory' && used > 0 && time() - used < ACCOUNT_RETENTION;
};

export function collectGarbage() {
	const keep = sessionKey();
	for (let name in (lsdir(RUN_ROOT) ?? []))
		if (name != keep && !recentlyUsed(`${RUN_ROOT}/${name}`) &&
			system(`rm -rf -- ${shellquote(`${RUN_ROOT}/${name}`)}`) != 0)
			log('warning', `stale run data not removed: ${name}`);
};

/* tmpfs 里这些结果只属于刚退出的账号，必须在切换锁内删完，新账号才不会读到 */
function dropAccountState() {
	for (let path in [ API_FILE, DELAY_FILE, SPEED_FILE, UPDATE_FILE, KICK_FILE, RUNTIME_VIEW ])
		unlink(path);
	for (let name in (lsdir(STATE_DIR) ?? []))
		if (match(name, /^(req|resp)-[a-f0-9]+\.(json|conf|err)$/))
			unlink(`${STATE_DIR}/${name}`);
	rmdir(DELAY_LOCK);
	rmdir(SPEED_LOCK);
	rmdir(UPDATE_LOCK);
};

/* 缺 geodata 时内核按 geox-url 现下 geoip.metadb 与 GeoSite.dat（约 12 MiB），规则用到 ASN 还要 ASN.mmdb（约 7.5 MiB）；
   已有 geodata 只留规则集与缓存的余量。写满会让 uci 把配置写成空文件 */
const GEODATA_RESERVE_KIB = 24 * 1024;
const RUN_RESERVE_KIB = 4 * 1024;

/* geodata 与账号无关，存一份共享，再硬链接进账号目录；回收账号目录不会删掉它 */
const GEO_DIR = `${CONF_DIR}/geodata`;
const BUNDLED_GEO_DIR = '/usr/share/ecycloud/geodata';

export function shareGeodata(runDir) {
	ensurePrivateDir(GEO_DIR);
	ensurePrivateDir(runDir);
	for (let name in [ 'geoip.metadb', 'GeoSite.dat' ]) {
		const shared = `${GEO_DIR}/${name}`;
		const local = `${runDir}/${name}`;
		if (!access(shared))
			for (let source in [ local, `${RUN_ROOT}/${name}`, `${BUNDLED_GEO_DIR}/${name}` ])
				if (access(source) && system(`ln -f -- ${shellquote(source)} ${shellquote(shared)}`) == 0)
					break;
		if (access(shared) && !access(local) && system(`ln -f -- ${shellquote(shared)} ${shellquote(local)}`) != 0)
			log('warning', `geodata not linked: ${name}`);
	}
};

/* 内核每记一个新 Fake-IP 域名就同步写一次 cache.db（闪存上实测约 41 KB）；
   它的路径固定为 <运行目录>/cache.db，只能用符号链接放到 tmpfs */
const CACHE_DIR = `${STATE_DIR}/cache`;
const CACHE_SYNC = 6 * 3600;
/* procd 先发 SIGTERM，5 秒后 SIGKILL */
const CORE_EXIT_WAIT = 10;

function cacheFiles(runDir) {
	const name = substr(runDir, length(RUN_ROOT) + 1);
	return index(runDir, `${RUN_ROOT}/`) == 0 && match(name, /^(\.none|[A-Za-z0-9][A-Za-z0-9_-]{0,63})$/)
		? { link: `${runDir}/cache.db`, live: `${CACHE_DIR}/${name}.db`, saved: `${runDir}/cache.db.saved` } : null;
};

function copyFile(from, to) {
	const temporary = `${to}.tmp`;
	if (system(`cp -f -- ${shellquote(from)} ${shellquote(temporary)} 2>/dev/null`) == 0 && rename(temporary, to))
		return true;
	unlink(temporary);
	return false;
};

function attachCache(runDir) {
	const files = cacheFiles(runDir);
	if (!files)
		return;
	ensurePrivateDir(CACHE_DIR);
	const kind = lstat(files.link)?.type;
	/* 旧版留下的，或内核认定缓存损坏后重建的闪存文件：它最新，tmpfs 里那份作废 */
	if (kind == 'file') {
		if (instances().core || !rename(files.link, files.saved))
			return;
		unlink(files.live);
	} else if (kind != null && readlink(files.link) != files.live && !unlink(files.link))
		return log('warning', 'fake-ip cache link not replaced');
	if (lstat(files.link) == null && !symlink(files.live, files.link))
		return log('warning', 'fake-ip cache stays on flash');
	if (!access(files.live) && access(files.saved) && !copyFile(files.saved, files.live))
		log('warning', 'fake-ip cache not restored');
};

/* 内核运行中也会写：拷出的副本与原文件再比一次，一致才写回闪存；与闪存上那份相同就不写。
   连续有新域名时这一轮放弃，返回 false 由看门狗稍后再试 */
function saveCache(runDir) {
	const files = cacheFiles(runDir);
	if (!files || readlink(files.link) != files.live || !access(files.live))
		return true;
	const copy = `${files.live}.copy`;
	for (let attempt = 0; attempt < 3; attempt++) {
		const digest = system(`cp -f -- ${shellquote(files.live)} ${shellquote(copy)} 2>/dev/null`) == 0 ? sha256File(copy) : '';
		if (!length(digest))
			break;
		if (digest != sha256File(files.live))
			continue;
		const free = freeKiB(runDir);
		if (digest != sha256File(files.saved) &&
		    ((free != null && free < (lstat(copy)?.size ?? 0) / 1024 + RUN_RESERVE_KIB) || !copyFile(copy, files.saved)))
			log('warning', 'fake-ip cache not saved to flash');
		unlink(copy);
		return true;
	}
	unlink(copy);
	return false;
};

/* 服务停止后由 init 脚本调用：等内核退出、写完地址池状态再写回闪存 */
export function persistCache() {
	const pid = +(instances().core?.pid ?? 0);
	for (let waited = 0; pid > 0 && access(`/proc/${pid}`) && waited < CORE_EXIT_WAIT * 10; waited++)
		sleep(100);
	for (let name in (lsdir(CACHE_DIR) ?? []))
		if (match(name, /\.db$/) && !saveCache(`${RUN_ROOT}/${substr(name, 0, length(name) - 3)}`))
			log('warning', 'fake-ip cache not saved to flash');
};

export function prepare(retrying) {
	panel.ensureAccountKey();
	const cfg = settings();
	const blocked = blockedState();
	const renewing = blocked?.renew == true;

	if (!retrying) {
		unlink(STOP_FILE);
		if (!renewing)
			unlink(BLOCK_FILE);
	} else if (stopping() || !cfg.enabled) {
		return false;
	}

	if (!panel.session().logged_in) {
		setError(panel.session().expired ? '登录已失效，请重新登录' : '尚未登录面板，请先在 LuCI 的「概览」页登录');
		return false;
	}
	touchAccountDir();
	shareGeodata(settings().runDir);
	attachCache(settings().runDir);
	collectGarbage();

	/* 内核随软件包依赖安装；手工拷入插件时会缺，此时没必要再去拉配置 */
	if (!access(mihomoBin(), 'x')) {
		setError('未找到 mihomo 内核，请在路由器上安装 mihomo-meta 后重试', true);
		return false;
	}

	const need = profile.geodataMissing(cfg.runDir) ? GEODATA_RESERVE_KIB : RUN_RESERVE_KIB;
	const free = freeKiB(CONF_DIR);
	if (free != null && free < need) {
		setError(sprintf('存储空间不足：路由器剩余 %d MiB，启动至少需要 %d MiB，请清理存储或扩容后重试', int(free / 1024), need / 1024));
		return false;
	}

	setState('preparing', '正在准备内核配置');

	let cached = profile.cached(access(profile.PENDING_FILE));
	let fetchedRemote = null;
	if (cached?.config) {
		const checked = profile.inspect(cached.config);
		if (!checked.ok || !profile.issuedReached(cached))
			cached = null;
	}

	if (!cached?.config) {
		const fetched = fetchProfile();
		if (!fetched.ok) {
			/* 401 是面板把账号/会话拒了（账号被禁用、令牌失效），原文照搬比「拉取配置失败」有指导性 */
			setState('failed', '', fetched.status == 401 ? fetched.msg : `拉取配置失败：${fetched.msg}`,
				fetched.status == 0 || fetched.status == 429 || fetched.status >= 500);
			return false;
		}
		const checked = profile.inspect(fetched.data.config);
		const refused = !checked.ok ? checked.error
			: !profile.authorized({ ...fetched.data, binding: sessionBinding() }) ? '配置离线授权无效，请刷新配置' : '';
		if (length(refused)) {
			if (renewing)
				log('warning', `面板未续期：${refused}`);
			setError(renewing ? blocked.reason : refused, renewing);
			return false;
		}
		cached = fetched.data;
		fetchedRemote = fetched.data;
	}

	setState('validating', profile.geodataMissing(cfg.runDir)
		? '正在校验配置：首次启动需由内核下载 GeoIP / GeoSite 数据，可能耗时数分钟'
		: '正在校验配置');

	const built = build(cached.config, { ...cfg, enabled: false }, clash.reserve());
	if (!built.ok) {
		setError(built.error, built.transient);
		return false;
	}
	if (fetchedRemote != null && !profile.store(fetchedRemote, true)) {
		setError('无法暂存已校验配置，请重试');
		return false;
	}

	unlink(BLOCK_FILE);
	clearRenewal();
	setState('starting', '正在启动内核');

	return true;
};

/* 续期被拒时每次重试都整份拉 /config/clash（面板 60 秒内只给 20 次），面板刚拒绝过，不必几秒后再问 */
const RENEW_RETRY = 30;
const RENEW_RETRY_MAX = 300;

export function retryPrepare() {
	const renewing = () => blockedState()?.renew == true;
	let delay = renewing() ? RENEW_RETRY : 1;
	while (!stopping() && settings().enabled && panel.session().logged_in) {
		const pendingAt = lstat(profile.PENDING_FILE)?.mtime;
		for (let waited = 0; waited < delay && lstat(profile.PENDING_FILE)?.mtime == pendingAt; waited++) {
			if (stopping() || !settings().enabled)
				return;
			sleep(1000);
		}
		if (prepare(true)) {
			if (!stopping() && settings().enabled)
				system(`trap "" HUP; ${INIT} start >/dev/null 2>&1 &`);
			return;
		}
		if (!state().retryable)
			return;
		delay = renewing() ? min(max(delay * 2, RENEW_RETRY), RENEW_RETRY_MAX) : min(delay * 2, 30);
	}
};

export function standby() {
	unlink(BLOCK_FILE);
	clearRenewal();
	setState('stopped', '');
	system('/usr/libexec/ecycloud-ctl revert >/dev/null 2>&1 &');
};

function applyKick(account) {
	const uci = cursor();
	uci.set('ecycloud', 'config', 'enabled', '0');
	commitConfig(uci);
	const reason = account?.data?.device_kick_reason ?? 'limit';
	markKicked(reason);
	standby();
	panel.ackDeviceKick();
	log('notice', 'kicked by device remove');
};

function kickedByNotice(account) {
	return account.ok && account.data?.device_kick_notice == true &&
		account.data?.device_kick_reason == 'remove';
};

export function startStandby() {
	if (coreRunning())
		return;

	const st = state();
	if (st.stage == 'preparing' || st.stage == 'validating' || st.stage == 'starting')
		return;

	/* 起不来的原因一分钟内多半不会变（账号被禁、面板 401、geodata 拉不到）：
	   每开一次节点页都重跑 prepare 会把限流的面板接口反复打满 */
	if (st.stage == 'failed' && time() - +st.updated < 60)
		return;

	if (!panel.session().logged_in)
		return;

	unlink(STOP_FILE);
	system(`${INIT} start >/dev/null 2>&1 &`);
};

export function deactivate() {
	const cfg = settings();
	let tunStopped = true;
	if (coreRunning()) {
		tunStopped = clash.setTunEnabled(false).ok;
		if (tunStopped && readJson(`${cfg.runDir}/config.json`)?.tun?.enable == true)
			tunStopped = profile.setRunTun(cfg.runDir, false);
	}
	const restored = network.revert();
	return restored && tunStopped;
};

/* renew：保留连接开关并重启服务，由 prepare / retry 继续向面板取配置 */
export function block(reason, renew) {
	if (!renew) {
		const uci = cursor();
		uci.set('ecycloud', 'config', 'enabled', '0');
		commitConfig(uci);
	}
	writePrivateJson(BLOCK_FILE, { reason, renew: renew == true });
	const marker = { session: creds().session_id, reason };
	if (!renew)
		clearRenewal();
	else if (sprintf('%J', readJson(RENEW_FILE)) != sprintf('%J', marker))
		writeFlashJson(RENEW_FILE, marker);
	unlink(PROFILE_FILE);
	unlink(profile.PENDING_FILE);
	profile.storeCatalog();
	deactivate();
	setError(reason, renew);
	system(`trap "" HUP; ${INIT} ${renew ? 'restart' : 'stop'} >/dev/null 2>&1 &`);
};

/* 规则集首次下载失败时内核要到下个更新间隔才重试：同一内核等满这段时间仍没加载完就先接管 */
const PROVIDER_WAIT = 60;
let providerWait = null;

export function activate(config) {
	const cfg = config ?? settings();
	if (!panel.session().logged_in || !profile.cached(access(profile.PENDING_FILE))) {
		block('配置离线授权或登录已失效，请重新登录或刷新配置');
		return false;
	}
	const pid = +(instances().core?.pid ?? 0);
	if (providerWait?.pid != pid)
		providerWait = { pid, since: time() };
	const providers = clash.providerProgress();
	if (providers.ready < providers.total) {
		if (time() - providerWait.since < PROVIDER_WAIT) {
			setState('starting', `正在加载规则集：${providers.ready}/${providers.total}`);
			return false;
		}
		log('warning', `rule providers ${providers.ready}/${providers.total} loaded after ${PROVIDER_WAIT}s, taking over anyway`);
	}
	const reset = clash.resetUrlTests();
	if (!reset.ok)
		log('warning', `url-test groups not reset: ${reset.error}`);
	const applied = network.apply(cfg);

	if (!applied.ok) {
		if (!stopping() && settings().enabled)
			setError(`透明代理规则未生效：${applied.error}`);
		return false;
	}
	if (cfg.mode == 'tun' && (!clash.setTunEnabled(true).ok || !clash.tunEnabled() || !profile.setRunTun(cfg.runDir, true))) {
		deactivate();
		setError('TUN 接管失败，已恢复网络设置');
		return false;
	}

	setState('running', cfg.mode == 'tun' ? 'TUN 模式已接管转发' : 'TPROXY 模式已接管转发');

	return true;
};

function emptyDelayJob() {
	return { queue: [], testing: [], failed: [], reselect: [], groups: {}, pid: 0 };
};

export function delayJob() {
	return readJson(DELAY_FILE) ?? emptyDelayJob();
};

function emptySpeedJob() {
	return { queue: [], testing: [], failed: [], speeds: {}, groups: {}, pid: 0 };
};

export function speedJob() {
	return readJson(SPEED_FILE) ?? emptySpeedJob();
};

function updateJob() {
	return readJson(UPDATE_FILE) ?? { tasks: [], pid: 0 };
};

function currentPid() {
	const m = match(readfile('/proc/self/status') ?? '', /Pid:\s+(\d+)/);
	return m ? +m[1] : 0;
};

function writeTestJob(path, update, owner) {
	ensurePrivateDir(STATE_DIR);
	const lock = open(path + '.lock', 'a', 0600);
	if (!lock)
		die('无法打开测试任务锁');
	if (!lock.lock('x')) {
		lock.close();
		die('无法锁定测试任务');
	}

	let saved = null;
	/* 后台更新可能自己触发内核重启，停机标记期间也要写回结果 */
	const writable = path == UPDATE_FILE || !stopping();
	try {
		if (update == null) {
			unlink(path);
			rmdir(path == DELAY_FILE ? DELAY_LOCK : SPEED_LOCK);
		} else if (writable) {
			const job = path == DELAY_FILE ? delayJob() : path == SPEED_FILE ? speedJob() : updateJob();
			if ((owner == null || job.pid == owner) && update(job) !== false) {
				const temporary = path + '.' + currentPid() + '.tmp';
				if (!writeJson(temporary, job) || !rename(temporary, path)) {
					unlink(temporary);
					die('无法保存测试任务');
				}
				saved = job;
			}
		}
	} catch (e) {
		lock.close();
		die(e.message);
	}
	lock.close();
	return saved;
};

export function cleanup() {
	ensurePrivateDir(STATE_DIR);
	writefile(STOP_FILE, '');
	writeTestJob(DELAY_FILE, null);
	writeTestJob(SPEED_FILE, null);

	if (!deactivate()) {
		setError('网络设置恢复失败');
		return false;
	}
	const blocked = readJson(BLOCK_FILE);
	if (length(blocked?.reason))
		setError(blocked.reason);
	else
		setState('stopped', '');
	return true;
};

/* 不等旧服务停下：内核只认当前账号目录。带节点凭据的配置随后删掉，规则集与缓存留给同账号下次登录 */
function retire(dir) {
	const uci = cursor();
	if (!uci.set('ecycloud', 'config', 'enabled', '0') || !commitConfig(uci))
		log('warning', 'connection flag not cleared');
	system(`(trap "" HUP; /usr/libexec/ecycloud-ctl retire ${shellquote(dir)}) >/dev/null 2>&1 &`);
};

/* 后台执行：拿到切换锁后若已有新账号登录或又开了连接就放弃，不能停掉新账号刚起的内核 */
export function retireSignedOut(dir) {
	if (!match(dir, /^\/etc\/ecycloud\/run\/(\.none|[A-Za-z0-9][A-Za-z0-9_-]{0,63})$/))
		return false;
	ensurePrivateDir(STATE_DIR);
	const authLock = open(`${STATE_DIR}/account-switch.lock`, 'ae', 0600);
	if (!authLock || !authLock.lock('x')) {
		authLock?.close();
		return false;
	}
	if (sessionValid() || settings().enabled)
		log('notice', 'new session active, old service left running');
	else {
		system(`${INIT} stop >/dev/null 2>&1`);
		const quoted = shellquote(dir);
		system(`rm -f -- ${quoted}/config.json ${quoted}/config.json.bak ${quoted}/kernel.json ${quoted}/ecy-panel-*.json`);
		collectGarbage();
	}
	authLock.close();
	return true;
};

export function changeSession(action, logout) {
	ensurePrivateDir(STATE_DIR);
	const authLock = open(`${STATE_DIR}/account-switch.lock`, 'ae', 0600);
	if (!authLock)
		return { ok: false, msg: '无法打开账户切换锁' };
	if (!authLock.lock('xn')) {
		authLock.close();
		return { ok: false, msg: '账户正在切换，请稍后重试' };
	}
	let result;
	try {
		if (!logout && panel.session().logged_in)
			die('请先退出当前账户');
		const dir = settings().runDir;
		if (logout)
			keepTrafficRank();
		result = action();
		if (logout) {
			dropAccountState();
			retire(dir);
		}
	} catch (e) {
		result = { ok: false, msg: e.message };
	}
	authLock.close();
	return result;
};

function withoutName(list, name) {
	const out = [];

	for (let item in (list ?? []))
		if (item != name)
			push(out, item);

	return out;
};

function withName(list, name) {
	for (let item in (list ?? []))
		if (item == name)
			return list;

	const out = [];

	for (let item in (list ?? []))
		push(out, item);

	push(out, name);
	return out;
};

function nameQueued(job, name) {
	for (let item in (job.queue ?? []))
		if (item == name)
			return true;

	for (let item in (job.testing ?? []))
		if (item == name)
			return true;

	return false;
};

function pendingNames(job) {
	const pending = {};

	for (let name in (job.queue ?? []))
		pending[name] = true;
	for (let name in (job.testing ?? []))
		pending[name] = true;

	return pending;
};

function pruneGroups(job) {
	const pending = pendingNames(job);
	const prev = job.groups;
	const next = {};

	if (type(prev) == 'object') {
		for (let group in prev) {
			const leaves = prev[group];
			if (type(leaves) != 'array')
				continue;
			for (let name in leaves) {
				if (pending[name]) {
					next[group] = leaves;
					break;
				}
			}
		}
	}

	job.groups = next;
};

function workerAlive() {
	const job = delayJob();
	return job.pid > 0 && access(`/proc/${job.pid}`);
};

export function delayActive() {
	return workerAlive();
};

function detachCtl(verb) {
	system(`trap "" HUP; /usr/libexec/ecycloud-ctl ${verb} >/dev/null 2>&1 &`);
};

function jobPending(job) {
	return length(job?.queue) || length(job?.testing) || length(job?.reselect);
};

function startDelayWorker() {
	const job = writeTestJob(DELAY_FILE, function(job) {
		if (workerAlive())
			return false;
		rmdir(DELAY_LOCK);

		for (let name in (job.testing ?? [])) {
			if (!length(name) || nameQueued({ queue: job.queue, testing: [] }, name))
				continue;
			push(job.queue, name);
		}

		job.testing = [];
		job.pid = 0;
	});
	if (job)
		detachCtl('delay');
};

export function ensureDelayWorker() {
	if (clash.ready() && jobPending(delayJob()) && !delayActive())
		startDelayWorker();
};

export function enqueueDelay(names, reselectGroup, testGroup) {
	const job = writeTestJob(DELAY_FILE, function(job) {
		pruneGroups(job);

		for (let name in names) {
			if (!length(name))
				continue;
			if (!nameQueued(job, name))
				push(job.queue, name);
			job.failed = withoutName(job.failed, name);
		}

		if (length(reselectGroup))
			job.reselect = withName(job.reselect, reselectGroup);

		if (length(testGroup)) {
			const leaves = [];
			for (let name in names)
				if (length(name))
					push(leaves, name);
			job.groups[testGroup] = leaves;
		}
	});
	if (job)
		startDelayWorker();
	return { ok: job != null };
};

function releaseDelayLock(self, failed) {
	return writeTestJob(DELAY_FILE, function(job) {
		if (failed) {
			for (let name in (job.queue ?? []))
				job.failed = withName(job.failed, name);
			job.queue = [];
			job.reselect = [];
		} else if (length(job.queue) || length(job.reselect)) {
			return false;
		}

		job.pid = 0;
		job.testing = [];
		job.groups = {};
		rmdir(DELAY_LOCK);
	}, self) != null;
};

export function runDelay() {
	const self = currentPid();
	let job = writeTestJob(DELAY_FILE, function(job) {
		if (!mkdir(DELAY_LOCK))
			return false;
		job.pid = self;
	});
	if (!job)
		return;
	let reported = false;

	while (true) {
		job = delayJob();
		if (stopping() || job.pid != self)
			return;

		if (!length(job.queue)) {
			for (let group in job.reselect) {
				if (stopping() || delayJob().pid != self)
					return;
				clash.reselect(group);
				job = writeTestJob(DELAY_FILE, function(job) {
					if (!length(job.queue))
						job.reselect = withoutName(job.reselect, group);
				}, self);
				if (!job)
					return;
			}

			if (releaseDelayLock(self))
				return;
			continue;
		}

		if (!clash.ready()) {
			if (!panel.session().logged_in || stopping() || state().stage == 'failed') {
				releaseDelayLock(self, true);
				return;
			}

			startStandby();
			sleep(1000);
			continue;
		}

		const batch = [];
		job = writeTestJob(DELAY_FILE, function(job) {
			while (length(batch) < DELAY_CONCURRENCY && length(job.queue)) {
				const name = shift(job.queue);
				push(batch, name);
				job.testing = withName(job.testing, name);
			}
		}, self);
		if (!job)
			return;

		if (loadNodes([ ...batch, ...(job.queue ?? []) ]).stale)
			refreshLater();
		const results = clash.delayBatch(batch, 5000);

		let report = false;
		job = writeTestJob(DELAY_FILE, function(job) {
			for (let name in batch) {
				const ok = +(results[name] ?? 0) > 0;
				if (ok && !reported) {
					report = true;
					reported = true;
				}
				job.testing = withoutName(job.testing, name);
				job.queue = withoutName(job.queue, name);
				job.failed = ok ? withoutName(job.failed, name) : withName(job.failed, name);
			}
			pruneGroups(job);
		}, self);
		if (!job)
			return;
		if (report)
			panel.reportNodeUsed();
	}
};

function speedWorkerAlive() {
	const job = speedJob();
	return job.pid > 0 && access(`/proc/${job.pid}`);
};

export function speedActive() {
	return speedWorkerAlive();
};

function startSpeedWorker() {
	const job = writeTestJob(SPEED_FILE, function(job) {
		if (speedWorkerAlive())
			return false;
		rmdir(SPEED_LOCK);

		for (let name in (job.testing ?? [])) {
			if (!length(name) || nameQueued({ queue: job.queue, testing: [] }, name))
				continue;
			push(job.queue, name);
		}
		job.testing = [];
		job.pid = 0;
	});
	if (job)
		detachCtl('speed');
};

export function ensureSpeedWorker() {
	if (clash.ready() && jobPending(speedJob()) && !speedActive())
		startSpeedWorker();
};

export function enqueueSpeed(names, testGroup) {
	const job = writeTestJob(SPEED_FILE, function(job) {
		for (let name in names) {
			if (!length(name))
				continue;
			if (!nameQueued(job, name))
				push(job.queue, name);
			job.failed = withoutName(job.failed, name);
		}

		if (length(testGroup)) {
			const leaves = [];
			for (let name in names)
				if (length(name))
					push(leaves, name);
			job.groups[testGroup] = leaves;
		}
	});
	if (job)
		startSpeedWorker();
	return { ok: job != null };
};

export function runSpeed() {
	const self = currentPid();
	let job = writeTestJob(SPEED_FILE, function(job) {
		if (!mkdir(SPEED_LOCK))
			return false;
		job.pid = self;
	});
	if (!job)
		return;
	let reported = false;

	while (true) {
		job = speedJob();
		if (stopping() || job.pid != self)
			return;

		if (!length(job.queue)) {
			job = writeTestJob(SPEED_FILE, function(job) {
				if (length(job.queue))
					return false;
				job.testing = [];
				job.groups = {};
				job.pid = 0;
				rmdir(SPEED_LOCK);
			}, self);
			if (job)
				return;
			continue;
		}

		if (!clash.ready()) {
			if (!panel.session().logged_in || stopping() || state().stage == 'failed') {
				writeTestJob(SPEED_FILE, function(job) {
					for (let name in (job.queue ?? []))
						job.failed = withName(job.failed, name);
					job.queue = [];
					job.testing = [];
					job.groups = {};
					job.pid = 0;
					rmdir(SPEED_LOCK);
				}, self);
				return;
			}

			startStandby();
			sleep(1000);
			continue;
		}

		let name;
		job = writeTestJob(SPEED_FILE, function(job) {
			name = shift(job.queue);
			if (name != null)
				job.testing = withName(job.testing, name);
		}, self);
		if (!job)
			return;
		if (name == null)
			continue;

		if (loadNodes([ name ]).stale)
			refreshLater();
		const res = clash.speedOne(name);
		const bps = +(res.bytes_per_second ?? 0);
		let ok = res.ok && bps > 0;
		if (stopping() || speedJob().pid != self)
			return;
		if (ok) {
			noteSpeedSuccess(name);
			const written = panel.reportSpeedTest(name, bps);
			const denied = written.data?.denied ?? [];
			if (length(denied) && !length(written.data?.allowed ?? [])) {
				noteSpeedDenied(name, +(denied[0]?.reset_at ?? 0));
				ok = false;
			}
		}
		if (ok && !reported) {
			panel.reportNodeUsed();
			reported = true;
		}

		job = writeTestJob(SPEED_FILE, function(job) {
			if (type(job.speeds) != 'object')
				job.speeds = {};
			if (ok)
				job.speeds[name] = bps;
			job.testing = withoutName(job.testing, name);
			job.queue = withoutName(job.queue, name);
			job.failed = ok ? withoutName(job.failed, name) : withName(job.failed, name);
		}, self);
		if (!job)
			return;
	}
};

/* 逐个 PUT 最长 30 秒，串在 rpcd 里会把整份 LuCI 堵住，改跟 delay / speed 一样脱开跑 */
export function runRuleProviders() {
	if (!clash.ready())
		return;

	for (let name, provider in (profile.cached()?.config?.['rule-providers'] ?? {})) {
		if (provider?.type != 'http')
			continue;
		const res = clash.updateRuleProvider(name);
		if (!res.ok)
			log('warning', `规则集「${name}」更新失败：${res.error}`);
	}
};

export function update(force, accountResponse, locale) {
	const cfg = settings();
	const session = panel.session();

	if (!session.logged_in)
		return { ok: false, error: '尚未登录面板' };

	const account = accountResponse ?? panel.refreshAccount(null, null, locale);
	const cached = profile.cached();
	if (account.restricted) {
		block(account.msg);
		return { ok: false, error: account.msg };
	}

	if (!account.ok && !force)
		return { ok: false, error: account.msg };

	if (kickedByNotice(account)) {
		applyKick(account);
		return { ok: true, changed: false };
	}
	const previous = readJson(`${cfg.runDir}/config.json`);
	const api = clash.endpoint() ?? clash.reserve();
	const speedReady = previous?.listeners?.[0]?.users?.[0]?.password == api.speed;

	/* config_revision 与 /config/revision 同值，profile 已经拿过：
	   /config/clash 是 90 秒超时、60 秒内只给 20 次的重接口，自动刷新时戳没变且未到面板给的更新间隔就别去打 */
	if (!force && speedReady && cached?.config?.['proxy-providers']?.[profile.NODE_PROVIDER] != null &&
	    length(account.data?.config_revision) && account.data.config_revision == cached?.revision && profile.authorized(cached, 3600) &&
	    !profile.updateDue(cached))
		return { ok: true, changed: false };

	const fetched = fetchProfile(locale);
	if (!fetched.ok)
		return { ok: false, error: fetched.msg };

	const checked = profile.inspect(fetched.data.config);
	if (!checked.ok)
		return { ok: false, error: checked.error };
	if (panel.session().id != session.id || !profile.authorized({ ...fetched.data, binding: sessionBinding() }))
		return { ok: false, error: '配置离线授权无效，请刷新配置' };

	if (speedReady && sprintf('%J', fetched.data.config) == sprintf('%J', cached?.config)) {
		profile.store(fetched.data);
		if (force && coreRunning())
			detachCtl('rules');
		return { ok: true, changed: false };
	}

	const built = build(fetched.data.config, cfg, api);
	if (!built.ok)
		return { ok: false, error: built.error };

	const running = coreRunning();
	const next = json(built.json);
	const nodesOnly = running && profile.canUpdateNodes(previous, next);
	const restart = running && !nodesOnly &&
		((previous?.dns?.enable == true && lc(previous.dns['enhanced-mode'] ?? '') == 'fake-ip') ||
		(next.dns?.enable == true && lc(next.dns['enhanced-mode'] ?? '') == 'fake-ip'));
	if ((!running || restart) && !profile.store(fetched.data, true)) {
		profile.rollback(cfg.runDir);
		return { ok: false, error: '无法暂存已校验配置，请重试' };
	}
	if (!running) {
		const st = state();
		if (st.stage == 'validating' || st.stage == 'preparing' || st.stage == 'starting')
			setState('stopped', '');

		return { ok: true, changed: true, reloaded: false };
	}
	if (nodesOnly) {
		const updated = clash.updateProxyProviders(next);
		if (!updated.ok) {
			const restored = profile.rollback(cfg.runDir) && clash.updateProxyProviders(previous).ok;
			return { ok: false, error: `${updated.error}${restored ? '' : '；恢复旧节点配置失败'}` };
		}
		profile.store(fetched.data);
		if (force)
			detachCtl('rules');
		if (cfg.enabled && network.applied()?.active == true)
			setState('running', '面板节点已更新，连接保持不变');
		return { ok: true, changed: true, reloaded: false };
	}

	if (restart) {
		setState('starting', '配置已更新，正在重启内核以保留 DNS 映射');
		system(`trap "" HUP; ${INIT} restart >/dev/null 2>&1 &`);
		return { ok: true, changed: true, reloaded: false };
	}

	const reloaded = clash.applyPayload(sprintf('%J', profile.kernelConfig(next)));
	if (!reloaded.ok) {
		profile.rollback(cfg.runDir);
		return { ok: false, error: reloaded.error };
	}

	profile.store(fetched.data);
	const reset = clash.resetUrlTests();
	if (!reset.ok)
		log('warning', `url-test groups not reset: ${reset.error}`);
	applySelectors();
	detachCtl('rules');

	if (cfg.enabled && network.applied()?.active == true)
		setState('running', '面板配置已热载');

	return { ok: true, changed: true, reloaded: true };
};

function updateWorkerAlive() {
	const job = updateJob();
	return job.pid > 0 && access(`/proc/${job.pid}`);
};

function finishTask(task, result) {
	task.state = 'done';
	task.ok = result.ok == true;
	task.msg = result.msg ?? '';
	task.changed = result.changed == true;
	task.reloaded = result.reloaded == true;
};

function startUpdateWorker() {
	const job = writeTestJob(UPDATE_FILE, function(job) {
		if (updateWorkerAlive())
			return false;
		rmdir(UPDATE_LOCK);
		for (let task in job.tasks)
			if (task.state == 'running')
				finishTask(task, { msg: UPDATE_INTERRUPTED });
		job.pid = 0;
	});
	if (job)
		detachCtl('update-tasks');
};

export function enqueueUpdate(kind, locale, group, name) {
	const session = panel.session().id;
	let id;
	writeTestJob(UPDATE_FILE, function(job) {
		const same = filter(job.tasks, task => task.state != 'done' && task.session == session &&
			task.kind == kind && task.locale == locale && task.group == group && task.name == name)[0];
		id = same?.id ?? randomHex(8);
		if (!same)
			push(job.tasks, { id, session, kind, locale, group, name, state: 'queued' });
		while (length(job.tasks) > UPDATE_KEEP && job.tasks[0].state == 'done')
			shift(job.tasks);
	});
	startUpdateWorker();
	return { ok: true, msg: '', pending: true, id };
};

refreshLater = () => enqueueUpdate('profile', '');

export function ensureUpdateWorker() {
	if (length(panel.pendingProbes()))
		enqueueUpdate('probe', '');
	else if (length(filter(updateJob().tasks, task => task.state == 'queued')) && !updateWorkerAlive())
		startUpdateWorker();
};

export function updateTasks() {
	const alive = updateWorkerAlive();
	const session = panel.session().id;
	return map(filter(updateJob().tasks, task => task.session == session), task => {
		const lost = task.state == 'running' && !alive;
		return { id: task.id, kind: task.kind, state: lost ? 'done' : task.state, ok: task.ok == true,
			msg: lost ? UPDATE_INTERRUPTED : task.msg ?? '', changed: task.changed == true, reloaded: task.reloaded == true };
	});
};

function selectUnloaded(group, name) {
	let loaded = loadNodes([ name ]);
	if (loaded.stale) {
		const refreshed = update(true);
		loaded = refreshed.ok ? loadNodes([ name ]) : { ok: false, error: refreshed.error };
	}
	if (!loaded.ok)
		return { msg: loaded.error };
	if (!clash.ready()) {
		rememberSelector(group, name);
		startStandby();
		return { ok: true };
	}
	const previous = clash.proxy(group).data?.now ?? '';
	const res = clash.select(group, name);
	if (!res.ok)
		return { msg: res.error };
	rememberSelector(group, name);
	if (length(previous) && previous != name)
		clash.closeVia(previous);
	return { ok: true };
};

function runUpdateTask(task) {
	if (task.session != panel.session().id)
		return { msg: UPDATE_INTERRUPTED };
	if (task.kind == 'probe') {
		panel.runProbes();
		return { ok: true };
	}
	if (task.kind == 'announcements')
		return panel.fetchAnnouncements(task.locale);
	if (task.kind == 'select')
		return selectUnloaded(task.group, task.name);
	if (task.kind == 'geo') {
		if (!clash.ready())
			return { msg: '内核未运行' };
		const runDir = settings().runDir;
		const before = profile.geoFingerprint(runDir);
		const res = clash.updateGeo();
		return res.ok ? { ok: true, changed: before != profile.geoFingerprint(runDir) } : { msg: res.error };
	}
	const res = update(task.kind == 'profile', null, task.locale);
	return { ok: res.ok, msg: res.error, changed: res.changed, reloaded: res.reloaded };
};

export function runUpdates() {
	const self = currentPid();
	let job = writeTestJob(UPDATE_FILE, function(job) {
		if (!mkdir(UPDATE_LOCK))
			return false;
		job.pid = self;
	});
	while (job) {
		let task = null;
		job = writeTestJob(UPDATE_FILE, function(job) {
			task = filter(job.tasks, item => item.state == 'queued')[0];
			if (task)
				task.state = 'running';
			else {
				job.pid = 0;
				rmdir(UPDATE_LOCK);
			}
		}, self);
		if (!job || !task)
			return;
		let result;
		try {
			result = runUpdateTask(task);
		} catch (e) {
			result = { msg: e.message };
		}
		job = writeTestJob(UPDATE_FILE, function(job) {
			for (let item in job.tasks)
				if (item.id == task.id)
					finishTask(item, result);
		}, self);
	}
};

const EXPIRY_WARN = 3 * 86400;
const EXPIRY_WARN_FILE = `${STATE_DIR}/expiry-warned.json`;

function warnSessionExpiry() {
	const saved = creds();
	const warned = readJson(EXPIRY_WARN_FILE);
	if (timestamp(saved.expires_at) - time() > EXPIRY_WARN ||
	    (warned?.session == saved.session_id && time() - +(warned?.at ?? 0) < 86400))
		return;
	log('warning', `登录将于 ${saved.expires_at} 到期，到期后连接会断开，请在 LuCI 退出并重新登录`);
	ensurePrivateDir(STATE_DIR);
	writeJson(EXPIRY_WARN_FILE, { session: saved.session_id, at: time() });
};

export function refresh() {
	let refreshed = time();
	let identityAt = 0;
	let accountAt = 0;
	let prepared = false;
	let connected = false;

	while (!stopping() && panel.session().logged_in) {
		warnSessionExpiry();
		const cfg = settings();
		const alive = coreRunning() && clash.ready();
		const wasConnected = connected;
		connected = alive && cfg.enabled && network.applied()?.active == true;
		if (alive && access(profile.PENDING_FILE)) {
			const pending = profile.cached(true);
			if (pending == null || (+(instances().core?.pid ?? 0) != pending.pending_pid && !profile.store(pending))) {
				block('无法提交已加载配置，请刷新配置');
				break;
			}
		}
		if (alive && !prepared) {
			applySelectors();
			prepared = true;
		} else if (!alive) {
			prepared = false;
		}
		if (!alive) {
			refreshed = time();
			identityAt = 0;
			accountAt = 0;
		} else {
			if (identityAt == 0 || time() - identityAt >= 60) {
				panel.touchIdentity(connected);
				identityAt = time();
			}
			const cached = panel.account();
			const interval = cfg.enabled && +(cached?.node_connector ?? 0) > 0 &&
				cached?.online_client_self != true ? 5 : 60;
			if (accountAt == 0 || time() - accountAt >= interval) {
				const account = panel.refreshAccount(connected);
				accountAt = time();
				if (account.restricted)
					block(account.msg);
				else if (kickedByNotice(account))
					applyKick(account);
				else if (account.ok && length(account.data?.config_revision) &&
					account.data.config_revision != profile.cached()?.revision) {
					const res = update(false, account);
					if (!res.ok)
						log('warning', `panel refresh failed: ${res.error}`);
					refreshed = time();
				}
			}
			if (cfg.refreshInterval > 0 && time() - refreshed >= cfg.refreshInterval * 60) {
				const res = update(false);
				if (!res.ok)
					log('warning', `panel refresh failed: ${res.error}`);
				refreshed = time();
			}
			if (!profile.authorized(profile.cached(), 3600) && time() - refreshed >= 60) {
				update(false);
				refreshed = time();
			}
		}
		if (alive)
			release.checkPeriodic(connected && !wasConnected);
		sleep(alive ? 5000 : 1000);
	}
};

export function collectStatistics() {
	while (!stopping() && panel.session().logged_in) {
		statistics.poll();
		sleep(5000);
	}
};

const RENEW_WAIT = 30;
/* 控制面连续这么久不响应即视为内核假死：进程还在，procd 不会自己重启 */
const HUNG_AFTER = 30;
const ACTIVATE_BACKOFF = 30;

export function watchdog() {
	let waited = 0;
	let renewal = null;
	let answered = { pid: 0, at: 0 };
	let retryDelay = 0;
	let retryAt = 0;
	let outage = 0;
	let cacheSavedAt = time();

	while (!stopping()) {
		if (!panel.session().logged_in) {
			/* 会话被面板吊销与主动退出一样，带节点凭据的配置不能留在盘上 */
			const dir = instances().core?.dir;
			block('登录已失效，请重新登录');
			if (dir)
				retire(dir);
			break;
		}
		const cfg = settings();
		if (!cfg.enabled)
			outage = 0;
		const core = instances().core;
		if (core && core.dir != cfg.runDir) {
			log('warning', 'kernel of a signed-out session stopped');
			system(`trap "" HUP; ${INIT} stop >/dev/null 2>&1 &`);
			break;
		}
		const record = network.applied();
		let active = record != null && record.active != false;
		const running = coreRunning();
		const alive = running && clash.ready();
		const wait = (alive && active && cfg.enabled) ? 5 : 1;
		const valid = profile.cached(access(profile.PENDING_FILE)) != null;
		if ((cfg.enabled || running) && !valid) {
			renewal ??= { id: enqueueUpdate('profile', readJson(PROFILE_FILE)?.locale ?? '').id, at: time() };
			const task = filter(updateTasks(), item => item.id == renewal.id)[0];
			if ((task?.state == 'done' || time() - renewal.at >= RENEW_WAIT) && !profile.cached(access(profile.PENDING_FILE))) {
				block(cfg.enabled ? '配置离线授权已到期，面板续期后将自动恢复连接' : '配置离线授权已到期，请刷新配置', cfg.enabled);
				break;
			}
		} else
			renewal = null;

		if (alive)
			answered = { pid: core.pid, at: time() };
		else if (running && core.pid == answered.pid && time() - answered.at >= HUNG_AFTER) {
			log('err', `core ${core.pid} unresponsive for ${HUNG_AFTER}s, killed for procd to respawn`);
			system(`kill -9 ${core.pid} 2>/dev/null`);
			answered = { pid: 0, at: 0 };
		}

		if (alive && cfg.enabled && active && !network.intact(record)) {
			log('warning', 'network takeover lost, reapplying');
			active = !deactivate();
		}

		if (alive && cfg.enabled && !active && valid) {
			if (time() >= retryAt) {
				active = activate(cfg);
				if (active && outage) {
					log('warning', sprintf('takeover restored %ds after the core became unreachable', time() - outage));
					outage = 0;
				}
				waited = 0;
				retryDelay = !active && state().stage == 'failed' ? min(max(retryDelay * 2, 1), ACTIVATE_BACKOFF) : 0;
				retryAt = time() + retryDelay;
			}

			if (active && (stopping() || !settings().enabled)) {
				deactivate();
				break;
			}
		} else if (alive && !cfg.enabled) {
			if (active || network.applied() != null)
				active = !deactivate();
			waited = 0;
			if (state().stage == 'starting' || state().stage == 'preparing' ||
				state().stage == 'validating' || state().stage == 'recovering') {
				setState('stopped', '');
			}
		} else if (!alive && (active || network.applied() != null)) {
			if (!outage)
				outage = time();
			active = !network.revert();
			if (active)
				setError('内核未响应，网络设置恢复失败，将继续重试');
			else {
				setState('recovering', '内核未响应，已撤下透明代理规则以保证局域网可用');
				log('err', 'core unreachable, transparent proxy rules reverted');
			}
		} else if (!alive) {
			waited += wait;
			if (waited == 300)
				setError('内核 300 秒内未就绪，请查看「日志」页');
		}

		if (alive) {
			ensureDelayWorker();
			ensureSpeedWorker();
		}
		if (alive && time() - cacheSavedAt >= CACHE_SYNC && saveCache(cfg.runDir))
			cacheSavedAt = time();
		ensureUpdateWorker();
		icons.ensure();

		sleep(wait * 1000);
	}
};
