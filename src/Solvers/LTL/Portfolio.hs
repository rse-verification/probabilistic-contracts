-- | this is the solver I intend to use: a portfolio solver
-- that runs all other solvers in parallell and once one solver
-- finishes it stops the others
module Solvers.LTL.Portfolio where

import           Control.Concurrent.Timeout (timeout)
import qualified Solvers.LTL.Aalta          as Aalta
import qualified Solvers.LTL.Black          as Black
import qualified Solvers.LTL.Spot           as Spot
import           Solvers.Solver
import           Specs.LTL


import           Control.Concurrent.Async
import           Control.Exception          (bracket)
import           Control.Monad              (forM)
import           Data.List                  (delete)


solve :: Formula -> IO SolverResult
solve = runSolversInParallel [ ("aalta", Aalta.solve)
                             , ("black", Black.solve)
                             , ("spot", Spot.solve)
                             ]

-- | this function runs all solvers in parallel and returns once any of them
-- gives a result. If all of them should fail then the error messages for them all
-- is returned.
runSolversInParallel :: [(String, Solver)] -> Formula -> IO SolverResult
runSolversInParallel solvers f =
  -- start all solvers in parallel. When this returns, normally or by an
  -- exception such as a timeout, the solvers still running are cancelled, and
  -- cancelling one kills its process and waits for it (see
  -- 'Solvers.Solver.readToolWithExitCode'). So no solver outlives this call,
  -- and other processes with the same names are not touched.
  -- (bracket starts them with exceptions masked, so unmask them in the
  -- threads, or they could not be cancelled while they run)
  bracket (forM solvers $ \(name, solver) -> asyncWithUnmask $ \unmask -> unmask $ do
             result <- solver f -- run the solvingAction
             pure (name, result))
          (mapM_ uninterruptibleCancel)
          -- wait for the first result / all of them to fail
          (\jobs -> waitResult jobs [])
  where
    waitResult :: [Async (String, SolverResult)] -> [(String, SolverResult)] -> IO SolverResult
    waitResult jobs errors = case jobs of
      -- all solvers failed
      []        -> do
        --putStrLn "all solvers failed"
        pure $ Failed ("all solvers failed")
      _ -> do
        (job, (name, solverRes)) <- waitAny jobs
        case solverRes of
          Completed b -> pure $ Completed b
          Failed err  -> waitResult (delete job jobs) []
          TimedOut    -> waitResult (delete job jobs) []


