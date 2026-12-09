using Alachisoft.NCache.Client;
using Dapper;
using Microsoft.Data.Sqlite;
using NCache.OSS.Dapper;
using Xunit;

namespace NCache.Dapper.Tests;

// DapperNCache stores its default provider in static state.
[CollectionDefinition("Dapper cache", DisableParallelization = true)]
public class DapperCacheCollection;

[Collection("Dapper cache")]
public class QueryCachedTests : IDisposable
{
    private const string Sql = "SELECT Id, Name, record_read(Age) AS Age FROM Users";
    private readonly string _key = $"dapper-{Guid.NewGuid():N}";
    private readonly string _connectionString = $"Data Source=dapper-{Guid.NewGuid():N};Mode=Memory;Cache=Shared";
    private readonly INCacheCacheProvider? _previousProvider = DapperNCache.CacheProvider;
    private readonly NCacheCacheProvider _provider;
    private readonly SqliteConnection _connection;
    private int _databaseReads;

    public QueryCachedTests()
    {
        var cacheName = Environment.GetEnvironmentVariable("NCACHE_CACHE_NAME") ?? "defaultCache";
        var server = Environment.GetEnvironmentVariable("NCACHE_SERVER");
        var cache = string.IsNullOrWhiteSpace(server)
            ? CacheManager.GetCache(cacheName)
            : CacheManager.GetCache(cacheName, new CacheConnectionOptions
            {
                ServerList = new List<ServerInfo> { new(server, 9800) }
            });
        _provider = new NCacheCacheProvider(cache);
        DapperNCache.CacheProvider = _provider;

        _connection = CreateConnection();
        _connection.Execute("CREATE TABLE Users (Id INTEGER PRIMARY KEY, Name TEXT NOT NULL, Age INTEGER NOT NULL)");
        _connection.Execute("INSERT INTO Users VALUES (1, 'Alice', 30)");
    }

    private SqliteConnection CreateConnection()
    {
        var connection = new SqliteConnection(_connectionString);
        connection.CreateFunction<int, int>("record_read", age =>
        {
            Interlocked.Increment(ref _databaseReads);
            // Keep the initial database read in flight while concurrent callers arrive.
            Thread.Sleep(100);
            return age;
        });
        connection.Open();
        return connection;
    }

    [Fact]
    public void CacheMiss_ReadsDatabaseAndStoresResult()
    {
        var users = _connection.QueryCached<User>(Sql, customCacheKey: _key).ToList();

        AssertUser(users, "Alice", 30);
        Assert.Equal(1, Volatile.Read(ref _databaseReads));
        AssertUser(_provider.Get<List<User>>(_key)!, "Alice", 30);
    }

    [Fact]
    public void CacheHit_ReturnsCachedResultWithoutReadingDatabase()
    {
        _connection.QueryCached<User>(Sql, customCacheKey: _key).ToList();
        _connection.Execute("UPDATE Users SET Name = 'Updated', Age = 31 WHERE Id = 1");

        var users = _connection.QueryCached<User>(Sql, customCacheKey: _key).ToList();

        AssertUser(users, "Alice", 30);
        Assert.Equal(1, Volatile.Read(ref _databaseReads));
    }

    [Fact]
    public void ForceUpdate_ReadsDatabaseAndReplacesCachedResult()
    {
        _connection.QueryCached<User>(Sql, customCacheKey: _key).ToList();
        _connection.Execute("UPDATE Users SET Name = 'Updated', Age = 31 WHERE Id = 1");

        var users = _connection.QueryCached<User>(Sql,
            options: new CacheOptions { ForceUpdate = true }, customCacheKey: _key).ToList();

        AssertUser(users, "Updated", 31);
        AssertUser(_provider.Get<List<User>>(_key)!, "Updated", 31);
        AssertUser(_connection.QueryCached<User>(Sql, customCacheKey: _key).ToList(), "Updated", 31);
        Assert.Equal(2, Volatile.Read(ref _databaseReads));
    }

    [Fact]
    public void CustomProvider_OverridesGlobalProvider()
    {
        // A separate provider over the same cache needs no second server cache in CI.
        var customProvider = new NCacheCacheProvider(_provider.Cache);
        DapperNCache.CacheProvider = null;

        var users = _connection.QueryCached<User>(Sql,
            cacheProvider: customProvider, customCacheKey: _key).ToList();
        _connection.Execute("DELETE FROM Users");
        var cached = _connection.QueryCached<User>(Sql,
            cacheProvider: customProvider, customCacheKey: _key).ToList();

        AssertUser(users, "Alice", 30);
        AssertUser(cached, "Alice", 30);
        AssertUser(customProvider.Get<List<User>>(_key)!, "Alice", 30);
        Assert.Equal(1, Volatile.Read(ref _databaseReads));
    }

    [Fact]
    public async Task ConcurrentCacheMisses_ExecuteDatabaseQueryOnce()
    {
        const int callers = 50;
        using var ready = new CountdownEvent(callers);
        using var start = new ManualResetEventSlim();
        var tasks = Enumerable.Range(0, callers).Select(_ => Task.Factory.StartNew(() =>
        {
            using var connection = CreateConnection();
            ready.Signal();
            if (!start.Wait(TimeSpan.FromSeconds(30)))
                throw new TimeoutException("Concurrent query start was not signaled.");

            return connection.QueryCached<User>(Sql,
                options: new CacheOptions { LockTimeout = TimeSpan.FromSeconds(60) },
                customCacheKey: _key).ToList();
        }, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default)).ToArray();

        var allReady = ready.Wait(TimeSpan.FromSeconds(30));
        start.Set();
        var results = await Task.WhenAll(tasks);

        Assert.True(allReady, "Concurrent callers did not all become ready in time.");
        Assert.All(results, users => AssertUser(users, "Alice", 30));
        Assert.Equal(1, Volatile.Read(ref _databaseReads));
    }

    private static void AssertUser(IReadOnlyCollection<User> users, string name, int age)
    {
        var user = Assert.Single(users);
        Assert.Equal(1, user.Id);
        Assert.Equal(name, user.Name);
        Assert.Equal(age, user.Age);
    }

    public void Dispose()
    {
        DapperNCache.CacheProvider = _previousProvider;
        _connection.Dispose();
        try
        {
            _provider.Remove(_key);
        }
        finally
        {
            _provider.Dispose();
        }
    }
}

[Serializable]
public class User
{
    public int Id { get; set; }
    public string Name { get; set; } = "";
    public int Age { get; set; }
}
